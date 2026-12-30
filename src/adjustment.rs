//! Invoke a native accessibility adjustment without synthesizing a tap.
use crate::{ClientError, Control, Dispatch, Result, Submission, Tree, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Adjustment {
    Increment,
    Decrement,
}

pub(super) fn negotiated(hello: &Value) -> Result<bool> {
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    let offers = |name: &str| commands.iter().any(|cmd| cmd == name);
    match (offers("adjust"), hello["fidelity"].get("adjust")) {
        (false, None) => Ok(false),
        (true, Some(mode)) if mode == "simulated" && offers("tree") => Ok(true),
        _ => Err(malformed()),
    }
}

fn stale() -> ClientError {
    ClientError("stale_target".into())
}

fn arguments(
    tree: &Tree,
    index: usize,
    point: Option<(f64, f64)>,
    direction: Adjustment,
) -> Result<Value> {
    if tree.partial || tree.scrolling || tree.transitioning || !wire::is_hex(&tree.revision, 64) {
        return Err(stale());
    }
    let (target, [left, top, width, height]) = tree
        .nodes
        .get(index)
        .and_then(wire::adjustment_target)
        .ok_or_else(stale)?;
    let (x, y) = point.unwrap_or((left + width / 2., top + height / 2.));
    tree.geometry.check_point(x, y)?;
    if !(left..left + width).contains(&x)
        || !(top..top + height).contains(&y)
        || tree
            .nodes
            .iter()
            .enumerate()
            .any(|(other, node)| other != index && node["adjustment"] == target)
    {
        return Err(stale());
    }
    Ok(json!({"revision":tree.geometry.revision,"x":x,"y":y,
        "target":target,"direction":direction}))
}

impl Control {
    pub(super) fn require_adjustment(&self) -> Result<()> {
        if !negotiated(&self.hello)? {
            return Err(ClientError("unsupported".into()));
        }
        if self.can_drive()? != Some(true) {
            return Err(ClientError("denied".into()));
        }
        Ok(())
    }

    /// Adjust the slider at a zero-based node index using its observed center.
    /// Use an unmodified, complete snapshot from this generation. After a
    /// change, read a fresh tree before submitting a new adjustment.
    pub fn adjust(
        &mut self,
        ticket: &str,
        tree: &Tree,
        index: usize,
        direction: Adjustment,
    ) -> Result<Submission<Dispatch>> {
        self.require_adjustment()?;
        self.dispatch("adjust", ticket, arguments(tree, index, None, direction)?)
    }

    /// Adjust at a specific logical point inside the same observed node,
    /// for example the point used for a hit test. The engine rechecks the
    /// target before dispatch and never falls back to a physical touch.
    pub fn adjust_at(
        &mut self,
        ticket: &str,
        tree: &Tree,
        index: usize,
        x: f64,
        y: f64,
        direction: Adjustment,
    ) -> Result<Submission<Dispatch>> {
        self.require_adjustment()?;
        self.dispatch(
            "adjust",
            ticket,
            arguments(tree, index, Some((x, y)), direction)?,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Hit, HitTest};
    use Adjustment::{Decrement, Increment};

    fn snapshot() -> Value {
        json!({
            "geometry":{"width":390,"height":844,"revision":7},
            "revision":"a".repeat(64),"partial":false,
            "nodes":[{"role":"slider","label":"Sensitive","frame":[10,20,33,44],
                "adjustment":"b".repeat(64),"value":"1"}]
        })
    }

    #[test]
    fn legacy_sliders_remain_readable_but_never_gain_an_action() {
        let mut hello = json!({"commands":["tree"],"fidelity":{}});
        assert_eq!(negotiated(&hello), Ok(false));
        let mut raw = snapshot();
        raw["nodes"][0]
            .as_object_mut()
            .unwrap()
            .remove("adjustment");
        let tree = Tree::parse(raw).unwrap();
        assert_eq!(arguments(&tree, 0, None, Increment), Err(stale()));
        hello["commands"] = json!(["tree", "adjust"]);
        assert_eq!(negotiated(&hello), Err(malformed()));
        hello["fidelity"]["adjust"] = "native".into();
        assert_eq!(negotiated(&hello), Err(malformed()));
        hello["fidelity"]["adjust"] = "simulated".into();
        assert_eq!(negotiated(&hello), Ok(true));
        for commands in [json!(["adjust"]), json!(["tree"])] {
            hello["commands"] = commands;
            assert_eq!(negotiated(&hello), Err(malformed()));
        }
    }

    #[test]
    fn adjustment_is_one_ticketed_write_with_exact_arguments() {
        let tree = Tree::parse(snapshot()).unwrap();
        let args = arguments(&tree, 0, None, Increment).unwrap();
        assert_eq!(
            args,
            json!({"revision":7,"x":26.5,"y":42.0,
            "target":"b".repeat(64),"direction":"increment"})
        );
        assert_eq!(wire::adjust(&args), Ok(()));
        let mut request: wire::Request = serde_json::from_value(json!({
            "v":2,"id":"test","cmd":"adjust","args":args,"auth":"a".repeat(64),
            "instance":"b".repeat(32),"generation":"c".repeat(32)
        }))
        .unwrap();
        let invalid = Err(wire::Error("invalid_request"));
        assert!(wire::changes_ui("adjust"));
        assert_eq!(request.validate(true), invalid);
        request.ticket = "d".repeat(32);
        assert_eq!(request.validate(true), Ok(()));
        for (key, bad) in [
            ("revision", json!(1.5)),
            ("revision", json!(-1)),
            ("target", json!("B".repeat(64))),
            ("target", json!("b".repeat(63))),
            ("direction", json!("up")),
            ("direction", json!({"increment":null})),
            ("x", Value::Null),
            ("y", json!(false)),
            ("extra", json!(1)),
        ] {
            let mut altered = args.clone();
            altered[key] = bad;
            assert_eq!(wire::adjust(&altered), invalid);
        }
        for key in ["revision", "x", "y", "target", "direction"] {
            let mut missing = args.clone();
            missing.as_object_mut().unwrap().remove(key);
            assert_eq!(wire::adjust(&missing), invalid);
        }
        for (key, bad) in [("x", -1), ("y", 65536)] {
            let mut altered = args.clone();
            altered[key] = bad.into();
            assert_eq!(wire::adjust(&altered), Err(wire::Error("outside_surface")));
        }
        let error = wire::Error::from_peer("stale_target");
        assert_eq!(error, wire::Error("stale_target"));
        assert_eq!(error.status(), 3);
    }

    #[test]
    fn tokens_are_limited_to_visible_native_sliders_and_excluded_from_debug() {
        let mut raw = snapshot();
        assert!(wire::sanitize_tree(&mut raw, false));
        let hit = HitTest {
            tree: Tree::parse(raw).unwrap(),
            hit: Hit::Exact { index: 0 },
            sequence: 1,
        };
        for debug in [format!("{:?}", hit.tree), format!("{hit:?}")] {
            assert!(!debug.contains(&"b".repeat(64)));
            assert!(!debug.contains("Sensitive"));
        }
        for (key, bad) in [
            ("adjustment", Value::Null),
            ("adjustment", json!("X".repeat(64))),
            ("role", json!("button")),
            ("role", json!("container")),
            ("frame", json!([10, 20, 0, 40])),
            ("frame", json!([10, 20, 1, -1])),
            ("frame", json!([1e308, 0, 1e308, 5])),
            ("webView", json!(0)),
        ] {
            let mut wrong = snapshot();
            wrong["nodes"][0][key] = bad;
            assert!(!wire::sanitize_tree(&mut wrong, true));
            assert_eq!(Tree::parse(wrong).unwrap_err(), malformed());
        }
        for flag in [
            "web",
            "secure",
            "disabled",
            "covered",
            "offscreen",
            "scrolling",
        ] {
            let mut raw = snapshot();
            raw["nodes"][0][flag] = false.into();
            assert!(wire::sanitize_tree(&mut raw, false));
            for bad in [json!(true), json!(0), Value::Null] {
                raw["nodes"][0][flag] = bad;
                assert!(!wire::valid_node(&raw["nodes"][0]));
            }
        }
    }

    #[test]
    fn only_one_still_target_can_own_the_observed_point() {
        let mut tree = Tree::parse(snapshot()).unwrap();
        let at = |tree: &Tree, x, y| arguments(tree, 0, Some((x, y)), Decrement);
        let args = at(&tree, 10., 20.).unwrap();
        assert_eq!(args["direction"], "decrement");
        assert_eq!(wire::adjust(&args), Ok(()));
        assert_eq!(at(&tree, 43., 40.), Err(stale()));
        assert_eq!(at(&tree, 12., 64.), Err(stale()));
        for (x, y) in [(-1., 20.), (390., 20.), (12., 844.), (f64::NAN, 20.)] {
            assert_eq!(at(&tree, x, y).unwrap_err().0, "outside_surface");
        }
        assert_eq!(arguments(&tree, 1, None, Increment), Err(stale()));
        for flag in ["partial", "scrolling", "transitioning"] {
            let mut raw = snapshot();
            raw[flag] = true.into();
            assert_eq!(at(&Tree::parse(raw).unwrap(), 10., 20.), Err(stale()));
        }
        tree.nodes.push(tree.nodes[0].clone());
        assert_eq!(at(&tree, 10., 20.), Err(stale()));
    }
}
