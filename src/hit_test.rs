//! Classify a logical point and return the exact tree used to resolve it.
use crate::{Control, Geometry, Result, Tree, decode, malformed, wire};
use serde_json::{Value, json};

/// Only a unique, visible leaf has an index into the accompanying tree.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Hit {
    /// The receiving view is itself an accessibility leaf.
    Exact {
        index: u32,
    },
    /// One accessible ancestor or virtual proxy describes the receiver.
    Grouped {
        index: u32,
    },
    Ambiguous,
    None,
    /// An incomplete tree cannot establish a unique receiver.
    Partial,
}

#[derive(Debug)]
pub struct HitTest {
    pub tree: Tree,
    pub hit: Hit,
    pub sequence: u64,
}

impl HitTest {
    /// Borrow the already redacted node from this observation. Never use an
    /// index against a different tree, even after another read of this point.
    pub fn node(&self) -> Option<&Value> {
        let index = self.hit.index()?;
        self.tree.nodes.get(index as usize)
    }

    fn decode(value: Value, expected: &Geometry) -> Result<Self> {
        let sequence = value["sequence"].as_u64().ok_or_else(malformed)?;
        let hit = Hit::marker(&value["hit"])?;
        let tree = Tree::parse(value)?;
        if tree.geometry.width != expected.width
            || tree.geometry.height != expected.height
            || tree.geometry.revision != expected.revision
        {
            return Err(malformed());
        }
        Ok(Self {
            tree,
            hit,
            sequence,
        })
    }
}

impl Control {
    /// Inspect a point without injecting input or reserving a ticket.
    pub fn hit_test(&mut self, geometry: &Geometry, x: f64, y: f64) -> Result<HitTest> {
        self.inspect_point(geometry, x, y, false)
    }

    /// Include identified layout groups in the tree. Groups themselves are
    /// never returned as the recipient of a touch.
    pub fn hit_test_with_containers(
        &mut self,
        geometry: &Geometry,
        x: f64,
        y: f64,
    ) -> Result<HitTest> {
        self.inspect_point(geometry, x, y, true)
    }

    fn inspect_point(
        &mut self,
        geometry: &Geometry,
        x: f64,
        y: f64,
        containers: bool,
    ) -> Result<HitTest> {
        geometry.check_point(x, y)?;
        let mut args = json!({"x":x,"y":y,"revision":geometry.revision});
        if containers {
            args["containers"] = true.into();
        }
        HitTest::decode(self.call("hit_test", "", args)?, geometry)
    }
}

impl Hit {
    pub fn index(self) -> Option<u32> {
        match self {
            Self::Exact { index } | Self::Grouped { index } => Some(index),
            _ => None,
        }
    }

    fn marker(value: &Value) -> Result<Self> {
        let fields = value.as_object().ok_or_else(malformed)?;
        let indexed = || {
            value["index"]
                .as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .ok_or_else(malformed)
        };
        match (value["kind"].as_str(), fields.len()) {
            (Some("exact"), 2) => Ok(Self::Exact { index: indexed()? }),
            (Some("grouped"), 2) => Ok(Self::Grouped { index: indexed()? }),
            (Some("ambiguous"), 1) => Ok(Self::Ambiguous),
            (Some("none"), 1) => Ok(Self::None),
            (Some("partial"), 1) => Ok(Self::Partial),
            _ => Err(malformed()),
        }
    }

    /// Shared by the native boundary and the public JSON client after
    /// filtering the tree. The marker cannot supply a second ID or label.
    #[doc(hidden)]
    pub fn validate(reply: &mut Value, point: &wire::HitQuery) -> Result<()> {
        let geometry: Geometry = decode(reply["geometry"].clone())?;
        let partial = reply["partial"].as_bool().ok_or_else(malformed)?;
        let hit = Self::marker(&reply["hit"])?;
        if geometry.revision != point.revision
            || geometry.check_point(point.x, point.y).is_err()
            || !reply["revision"]
                .as_str()
                .is_some_and(|s| wire::is_hex(s, 64))
            || reply["sequence"].as_u64().is_none_or(|s| s == 0)
            || reply.get("unchanged").is_some()
            || partial != (hit == Self::Partial)
        {
            return Err(malformed());
        }
        if let Some(index) = hit.index() {
            let node = reply["nodes"].get(index as usize).ok_or_else(malformed)?;
            let [x, y, width, height]: [f64; 4] = decode(node["frame"].clone())?;
            // The covered flag describes the center of a frame. Another
            // point on the same view can be unobstructed.
            if node["role"] == "container"
                || node.get("offscreen").is_some_and(|flag| flag != false)
                || !(x + width).is_finite()
                || !(y + height).is_finite()
                || !(x..x + width).contains(&point.x)
                || !(y..y + height).contains(&point.y)
            {
                return Err(malformed());
            }
        }
        reply
            .as_object_mut()
            .ok_or_else(malformed)?
            .retain(|key, _| {
                matches!(
                    key.as_str(),
                    "hit"
                        | "nodes"
                        | "geometry"
                        | "partial"
                        | "revision"
                        | "sequence"
                        | "web"
                        | "scrolling"
                        | "transitioning"
                )
            });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot() -> Value {
        json!({"revision":"a".repeat(64),"sequence":7,"partial":false,
            "geometry":{"revision":4,"width":390,"height":844},
            "nodes":[{"role":"container","id":"group","frame":[0,0,100,100]},
                {"role":"textField","frame":[10,20,30,40],"secure":true,
                 "value":"private-input","covered":true}],
            "hit":{"kind":"exact","index":1}})
    }

    fn inspect(mut reply: Value) -> Result<HitTest> {
        let query = wire::HitQuery::parse(&json!({"x":10,"y":20,"revision":4,"containers":true}))?;
        if !wire::sanitize_tree(&mut reply, query.containers) {
            return Err(malformed());
        }
        Hit::validate(&mut reply, &query)?;
        assert!(!reply.to_string().contains("private-input"));
        let geometry = Geometry {
            revision: 4,
            width: 390.,
            height: 844.,
        };
        HitTest::decode(reply, &geometry)
    }

    #[test]
    fn hit_preserves_motion_flags_without_accepting_arbitrary_metadata() {
        let mut raw = snapshot();
        assert!(!inspect(raw.clone()).unwrap().tree.transitioning);
        raw["transitioning"] = true.into();
        assert!(inspect(raw.clone()).unwrap().tree.transitioning);
        raw["nodes"][1]["scrolling"] = true.into();
        assert_eq!(inspect(raw.clone()).unwrap_err(), malformed());
        raw["scrolling"] = true.into();
        raw["extra"] = "private-input".into();
        let observation = inspect(raw.clone()).unwrap();
        assert!(observation.tree.scrolling && observation.tree.transitioning);
        assert_eq!(observation.node().unwrap()["scrolling"], true);
        assert!(observation.node().unwrap().get("transitioning").is_none());
        raw["transitioning"] = "yes".into();
        assert_eq!(inspect(raw.clone()).unwrap_err(), malformed());
        raw["transitioning"] = false.into();
        raw["scrolling"] = "yes".into();
        assert_eq!(inspect(raw).unwrap_err(), malformed());
    }

    #[test]
    fn classification_can_only_reference_the_current_redacted_tree() {
        for (kind, hit) in [
            ("exact", Hit::Exact { index: 1 }),
            ("grouped", Hit::Grouped { index: 1 }),
            ("none", Hit::None),
            ("ambiguous", Hit::Ambiguous),
            ("partial", Hit::Partial),
        ] {
            let mut raw = snapshot();
            raw["hit"] = json!({"kind":kind});
            raw["extra"] = "private-input".into();
            raw["partial"] = (hit == Hit::Partial).into();
            if let Some(index) = hit.index() {
                raw["hit"]["index"] = index.into();
            }
            let result = inspect(raw).unwrap();
            assert_eq!(result.hit, hit);
            assert_eq!(result.sequence, 7);
            assert_eq!(result.node(), hit.index().map(|_| &result.tree.nodes[1]));
            assert!(result.tree.nodes[1].get("value").is_none());
        }
        for bad in [
            json!({"kind":"exact"}),
            json!({"kind":"grouped","index":null}),
            json!({"kind":"exact","index":0}),
            json!({"kind":"grouped","index":2}),
            json!({"kind":"exact","index":1.0}),
            json!({"kind":"grouped","index":-1}),
            json!({"kind":"exact","index":4294967297_u64}),
            json!({"kind":"none","index":null}),
            json!({"kind":"ambiguous","index":1}),
            json!({"kind":"partial"}),
            json!({"kind":"other"}),
            json!({"kind":"exact","index":1,"id":"extra"}),
            json!({"kind":"grouped","index":1,"label":"extra"}),
        ] {
            let mut raw = snapshot();
            raw["hit"] = bad;
            assert_eq!(inspect(raw).unwrap_err(), malformed());
        }
    }

    #[test]
    fn hits_are_bound_to_a_visible_frame_and_the_supplied_geometry() {
        for (path, bad) in [
            ("/nodes/1/frame", json!([0, 0, 10, 40])),
            ("/nodes/1/frame", json!([0, 0, 25, 20])),
            ("/nodes/1/frame", json!([11, 0, 25, 25])),
            ("/nodes/1/frame", json!([10, 20, 0, 0])),
            ("/nodes/1/secure", json!(1)),
            ("/geometry/revision", json!(5)),
            ("/geometry/width", json!(10)),
            ("/geometry/height", json!(845)),
            ("/partial", json!(true)),
            ("/revision", json!("A".repeat(64))),
            ("/sequence", json!(0)),
        ] {
            let mut raw = snapshot();
            *raw.pointer_mut(path).unwrap() = bad;
            assert_eq!(inspect(raw).unwrap_err(), malformed());
        }
        let mut raw = snapshot();
        raw["nodes"][1]["offscreen"] = true.into();
        assert_eq!(inspect(raw).unwrap_err(), malformed());
        assert!(!wire::sanitize_tree(&mut snapshot(), false));
    }

    #[test]
    fn a_web_snapshot_is_partial_and_cannot_select_a_node() {
        let mut raw = snapshot();
        raw["nodes"][1]["web"] = true.into();
        raw["nodes"][1]["webView"] = 0.into();
        raw["web"] = json!({"views":1,"observed":1,"note":"private-input"});
        raw["nodes"][1]["label"] = "private-input".into();
        raw["nodes"][1]["id"] = "private-input".into();
        assert_eq!(inspect(raw.clone()).unwrap_err(), malformed());
        raw["partial"] = true.into();
        assert_eq!(inspect(raw.clone()).unwrap_err(), malformed());
        raw["hit"] = json!({"kind":"partial","index":1});
        assert_eq!(inspect(raw.clone()).unwrap_err(), malformed());
        raw["hit"] = json!({"kind":"partial"});
        let result = inspect(raw).unwrap();
        assert!(result.node().is_none());
        assert!(result.tree.partial);
    }

    #[test]
    fn index_space_cannot_exceed_the_native_or_web_projection() {
        let node = json!({"role":"other","frame":[0,0,1,1]});
        let mut raw = json!({"partial":false,"nodes":vec![node.clone();4096]});
        assert!(wire::sanitize_tree(&mut raw, false));
        raw["nodes"].as_array_mut().unwrap().push(node);
        assert!(!wire::sanitize_tree(&mut raw, false));

        let item = json!({"role":"link","frame":[0,0,1,1],"web":true,"webView":3});
        let mut web = json!({"partial":true,"nodes":vec![item.clone();96]});
        assert!(wire::sanitize_tree(&mut web, false));
        web["nodes"].as_array_mut().unwrap().push(item);
        assert!(!wire::sanitize_tree(&mut web, false));
    }
}
