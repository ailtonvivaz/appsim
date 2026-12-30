use crate::{ClientError, Control, Result, Tree, decode, malformed, wire};
use serde_json::{Value, json};

/// A conditional read always describes a new observation. Its sequence is
/// independent of both the tree revision and the numeric geometry revision.
#[derive(Debug)]
pub enum TreeUpdate {
    /// Replace the cached tree. Check `tree.partial` before assuming coverage.
    Full { tree: Tree, sequence: u64 },
    /// The complete observation matches the requested revision.
    Unchanged { revision: String, sequence: u64 },
}

impl Control {
    /// Read against an unmodified snapshot from this generation. A partial
    /// snapshot must always be refreshed, even when its revision matches.
    /// Discard cached observations on relaunch.
    pub fn tree_since(&mut self, previous: &Tree) -> Result<TreeUpdate> {
        self.conditional_tree(previous, false)
    }

    /// Include identified layout groups. A node with role `container`
    /// provides an ID and frame for inspection only. Target a control inside
    /// the group for interaction. Requires explicit support in `hello`.
    pub fn tree_with_containers(&mut self) -> Result<Tree> {
        let args = tree_args(&self.hello, None, true)?;
        Tree::parse(self.call("tree", "", args)?)
    }

    /// Refresh an observation from [`Self::tree_with_containers`]. Keep its
    /// cache separate from ordinary trees and discard it on relaunch.
    pub fn tree_with_containers_since(&mut self, previous: &Tree) -> Result<TreeUpdate> {
        self.conditional_tree(previous, true)
    }

    fn conditional_tree(&mut self, previous: &Tree, containers: bool) -> Result<TreeUpdate> {
        let args = tree_args(&self.hello, Some(previous), containers)?;
        TreeUpdate::decode(previous, self.call("tree", "", args)?)
    }
}

pub(super) fn require_containers(hello: &Value) -> Result<()> {
    match hello.get("supports_tree_containers") {
        Some(Value::Bool(true)) => Ok(()),
        None | Some(Value::Bool(false)) => Err(ClientError("unsupported".into())),
        _ => Err(malformed()),
    }
}

fn tree_args(hello: &Value, previous: Option<&Tree>, containers: bool) -> Result<Value> {
    let mut args = json!({});
    if containers {
        require_containers(hello)?;
        args["containers"] = true.into();
    }
    if let Some(tree) = previous {
        if !valid_snapshot(tree) {
            return Err(ClientError("invalid_request".into()));
        }
        args["since"] = tree.revision.clone().into();
    }
    Ok(args)
}

fn valid_snapshot(tree: &Tree) -> bool {
    wire::is_hex(&tree.revision, 64) && tree.geometry.valid()
}

/// An unchanged observation reuses all cached state, including motion flags.
/// Mixing a new flag into a cached tree would make its revision misleading.
pub(super) fn valid_unchanged(reply: &Value, expected: Option<&str>) -> bool {
    expected.is_some_and(|revision| wire::is_hex(revision, 64) && reply["revision"] == revision)
        && reply["sequence"].as_u64().is_some_and(|n| n > 0)
        && reply.get("partial").is_none_or(|v| v == false)
        && ["geometry", "scrolling", "transitioning", "nodes"]
            .into_iter()
            .all(|key| reply.get(key).is_none())
}

impl Tree {
    pub(super) fn parse(reply: Value) -> Result<Self> {
        // An unchanged marker never supplies a fresh, full observation.
        if reply.get("unchanged").is_some_and(|v| v != false) {
            return Err(malformed());
        }
        let tree: Tree = decode(reply)?;
        if !valid_snapshot(&tree)
            || !tree
                .nodes
                .iter()
                .all(|node| wire::valid_node(node) && (tree.scrolling || node["scrolling"] != true))
        {
            return Err(malformed());
        }
        Ok(tree)
    }
}

impl TreeUpdate {
    fn decode(previous: &Tree, reply: Value) -> Result<Self> {
        let sequence = reply["sequence"]
            .as_u64()
            .filter(|n| *n > 0)
            .ok_or_else(malformed)?;
        match reply.get("unchanged") {
            Some(Value::Bool(true)) => {
                if previous.partial || !valid_unchanged(&reply, Some(&previous.revision)) {
                    return Err(malformed());
                }
                Ok(Self::Unchanged {
                    revision: previous.revision.clone(),
                    sequence,
                })
            }
            None | Some(Value::Bool(false)) => {
                let tree = Tree::parse(reply)?;
                Ok(Self::Full { tree, sequence })
            }
            _ => Err(malformed()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot() -> Value {
        json!({
            "revision": "a".repeat(64), "sequence": 4, "partial": false,
            "geometry": {"width": 393, "height": 852, "revision": 1},
            "nodes": [{"role": "button", "frame": [0, 2, 100, 44]}],
            "future": true
        })
    }

    #[test]
    fn container_reads_require_explicit_support_without_changing_legacy_requests() {
        let mut previous = Tree::parse(snapshot()).unwrap();
        for hello in [json!({}), json!({"supports_tree_containers": false})] {
            for cache in [None, Some(&previous)] {
                assert_eq!(tree_args(&hello, cache, true).unwrap_err().0, "unsupported");
            }
            assert_eq!(
                tree_args(&hello, Some(&previous), false).unwrap(),
                json!({"since": previous.revision})
            );
        }
        let invalid = json!({"supports_tree_containers": "true"});
        assert_eq!(tree_args(&invalid, None, true).unwrap_err(), malformed());
        let hello = json!({"supports_tree_containers": true});
        assert_eq!(
            tree_args(&hello, None, true).unwrap(),
            json!({"containers":true})
        );
        assert_eq!(
            tree_args(&hello, Some(&previous), true).unwrap(),
            json!({"containers":true,"since":previous.revision})
        );
        previous.revision.clear();
        assert_eq!(
            tree_args(&hello, Some(&previous), true).unwrap_err().0,
            "invalid_request"
        );
    }

    #[test]
    fn container_nodes_require_an_explicit_id_and_exclude_text() {
        let previous = Tree::parse(snapshot()).unwrap();
        let mut reply = snapshot();
        reply["nodes"][0] =
            json!({"role":"container","id":"group","frame":[1,2,3,4],"future":true});
        let tree = Tree::parse(reply.clone()).unwrap();
        assert_eq!(tree.nodes[0], reply["nodes"][0]);
        for (field, value) in [
            ("id", Value::Null),
            ("id", json!("")),
            ("id", json!(7)),
            ("label", json!("group")),
            ("value", json!("text")),
            ("frame", json!([0, 0, "3", 4])),
        ] {
            let mut bad = reply.clone();
            bad["nodes"][0][field] = value;
            assert_eq!(Tree::parse(bad.clone()).unwrap_err(), malformed());
            assert_eq!(TreeUpdate::decode(&previous, bad).unwrap_err(), malformed());
        }
        reply["nodes"][0].as_object_mut().unwrap().remove("id");
        assert_eq!(Tree::parse(reply).unwrap_err(), malformed());
    }

    #[test]
    fn unchanged_requires_a_complete_matching_observation() {
        let mut previous: Tree = decode(snapshot()).unwrap();
        let same =
            json!({"unchanged": true, "revision": previous.revision, "sequence": 5, "future": 1});
        assert!(matches!(
            TreeUpdate::decode(&previous, same.clone()).unwrap(),
            TreeUpdate::Unchanged { revision, sequence: 5 } if revision == previous.revision
        ));
        assert!(!valid_unchanged(&same, None));
        previous.transitioning = true;
        assert!(matches!(
            TreeUpdate::decode(&previous, same.clone()).unwrap(),
            TreeUpdate::Unchanged { .. }
        ));
        for (field, value) in [
            ("revision", json!("b".repeat(64))),
            ("revision", Value::Null),
            ("sequence", json!(0)),
            ("sequence", json!("5")),
            ("unchanged", json!(1)),
            ("partial", json!(true)),
            ("scrolling", json!(true)),
            ("transitioning", json!(true)),
            ("transitioning", json!(false)),
            ("transitioning", Value::Null),
            ("nodes", json!([])),
            ("geometry", json!({})),
        ] {
            let mut bad = same.clone();
            bad[field] = value;
            assert_eq!(TreeUpdate::decode(&previous, bad).unwrap_err(), malformed());
        }
        previous.partial = true;
        assert_eq!(
            TreeUpdate::decode(&previous, same).unwrap_err(),
            malformed()
        );
    }

    #[test]
    fn transitions_belong_to_the_whole_snapshot_including_conditional_refreshes() {
        let previous = Tree::parse(snapshot()).unwrap();
        assert!(!previous.transitioning);
        for active in [true, false] {
            let mut raw = snapshot();
            raw["transitioning"] = active.into();
            raw["revision"] = "b".repeat(64).into();
            assert!(wire::sanitize_tree(&mut raw, false));
            assert!(matches!(
                TreeUpdate::decode(&previous, raw.clone()).unwrap(),
                TreeUpdate::Full { tree, .. } if tree.transitioning == active && !tree.scrolling
            ));
            raw["nodes"][0]["transitioning"] = active.into();
            assert!(!wire::sanitize_tree(&mut raw, false));
            assert_eq!(Tree::parse(raw).unwrap_err(), malformed());
        }
        for invalid in [json!(1), json!("true"), Value::Null] {
            let mut raw = snapshot();
            raw["transitioning"] = invalid;
            assert!(!wire::sanitize_tree(&mut raw, false));
            assert_eq!(Tree::parse(raw).unwrap_err(), malformed());
        }
    }

    #[test]
    fn a_moving_center_requires_a_moving_tree() {
        let mut raw = snapshot();
        assert!(!Tree::parse(raw.clone()).unwrap().scrolling);
        raw["nodes"][0]["scrolling"] = true.into();
        assert_eq!(Tree::parse(raw.clone()).unwrap_err(), malformed());
        raw["scrolling"] = true.into();
        assert!(Tree::parse(raw.clone()).unwrap().scrolling);
        raw["nodes"][0]["scrolling"] = json!("true");
        assert_eq!(Tree::parse(raw.clone()).unwrap_err(), malformed());
        raw["nodes"][0]["scrolling"] = true.into();
        raw["scrolling"] = json!(1);
        assert_eq!(Tree::parse(raw).unwrap_err(), malformed());
    }

    #[test]
    fn full_refresh_can_match_even_a_partial_revision() {
        for partial in [false, true] {
            let mut reply = snapshot();
            reply["partial"] = partial.into();
            let previous: Tree = decode(reply.clone()).unwrap();
            assert!(matches!(
                TreeUpdate::decode(&previous, reply).unwrap(),
                TreeUpdate::Full { tree, sequence: 4 }
                    if tree.revision == previous.revision && tree.partial == partial
            ));
        }
    }

    #[test]
    fn incomplete_or_invalid_refresh_is_rejected() {
        let previous: Tree = decode(snapshot()).unwrap();
        for field in ["geometry", "revision", "sequence", "nodes", "partial"] {
            let mut reply = snapshot();
            reply.as_object_mut().unwrap().remove(field);
            assert_eq!(
                TreeUpdate::decode(&previous, reply).unwrap_err(),
                malformed()
            );
        }
        for (path, value) in [
            ("/geometry/width", json!(0)),
            ("/geometry/height", json!(65537)),
            ("/geometry/revision", json!("1")),
            ("/nodes/0/frame", json!([1, 2, 3])),
            ("/nodes/0/role", Value::Null),
            ("/revision", json!("A".repeat(64))),
            ("/sequence", json!(-1)),
        ] {
            let mut reply = snapshot();
            *reply.pointer_mut(path).unwrap() = value;
            assert_eq!(
                TreeUpdate::decode(&previous, reply).unwrap_err(),
                malformed()
            );
        }
    }
}
