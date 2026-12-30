//! Layout groups are opt-in. Only an ordinary control receives a tap.
use super::*;
use appsim::TreeUpdate;
use serde_json::json;

fn full(update: appsim::Result<TreeUpdate>) -> Tree {
    let TreeUpdate::Full { tree, .. } = update.unwrap() else {
        panic!("expected a fresh tree");
    };
    tree
}

fn check_group(plain: &Tree, expanded: &Tree, id: &str) {
    assert!(!plain.partial && !expanded.partial);
    assert_ne!(plain.revision, expanded.revision);
    assert_eq!(plain.geometry.revision, expanded.geometry.revision);
    let mut groups = expanded
        .nodes
        .iter()
        .filter(|n| n["role"] == "container" && n["id"] == id);
    let group = groups.next().expect("missing group");
    assert!(groups.next().is_none(), "duplicate group");
    assert!(group.get("label").is_none() && group.get("value").is_none());
    for (i, expected) in [24., 90., 320., 190.].into_iter().enumerate() {
        assert_eq!(group["frame"][i].as_f64(), Some(expected));
    }
    assert!(
        expanded
            .nodes
            .iter()
            .filter(|n| n["role"] != "container")
            .eq(plain.nodes.iter())
    );
    assert!(
        !serde_json::to_string(&expanded.nodes)
            .unwrap()
            .contains("-canary")
    );
    for hidden in ["hidden", "excluded", "transparent"] {
        let child = format!("{hidden}-child");
        assert!(
            !expanded
                .nodes
                .iter()
                .any(|n| n["id"] == hidden || n["id"] == child)
        );
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the accessibility fixture"]
fn identified_groups_have_independent_revisions_and_preserve_partial_coverage() {
    let options = LaunchOptions {
        offline: Some(true),
        ..Default::default()
    };
    let run = Run::start("accessibility/Counter.app", options);
    run.wait(true);
    let mut driver = run.owner.connect(&run.target).unwrap();
    let viewer = run.owner.grant(&run.target, "observer").unwrap();
    let mut reader = viewer.connect(&run.target).unwrap();
    let tap = |driver: &mut Control, tree: &Tree, id: &str| {
        let (x, y) = center(tree, id);
        dispatched(driver.tap(&run.ticket(), &tree.geometry, x, y));
    };

    assert_eq!(
        reader.call("settle", "", json!({"quiet_ms": 150})).unwrap()["stable"],
        true
    );
    let plain = reader.tree().unwrap();
    assert!(!plain.nodes.iter().any(|n| n["role"] == "container"));
    for id in ["heading", "rename", "anonymous-child", "budget"] {
        assert!(plain.nodes.iter().any(|n| n["id"] == id), "missing {id}");
    }
    assert!(
        plain
            .nodes
            .iter()
            .any(|n| n["id"] == "secret" && n["secure"] == true && n.get("value").is_none())
    );
    let initial = reader.tree_with_containers().unwrap();
    check_group(&plain, &initial, "group");
    assert!(matches!(
        reader.tree_with_containers_since(&initial).unwrap(),
        TreeUpdate::Unchanged { revision, .. } if revision == initial.revision
    ));
    assert_eq!(
        full(reader.tree_with_containers_since(&plain)).revision,
        initial.revision
    );
    assert_eq!(full(reader.tree_since(&initial)).revision, plain.revision);

    // Only the group's identifier changes. The original leaf cache stays valid.
    tap(&mut driver, &plain, "rename");
    let renamed = full(reader.tree_with_containers_since(&initial));
    check_group(&plain, &renamed, "group-renamed");
    assert!(!renamed.nodes.iter().any(|n| n["id"] == "group"));
    assert_ne!(renamed.revision, initial.revision);
    assert!(matches!(
        reader.tree_since(&plain).unwrap(),
        TreeUpdate::Unchanged { revision, .. } if revision == plain.revision
    ));

    // The sparse list exceeds the traversal budget. A matching revision
    // cannot turn limited coverage into a complete observation.
    tap(&mut driver, &plain, "budget");
    let limited = full(reader.tree_with_containers_since(&renamed));
    assert!(limited.partial);
    assert!(
        limited
            .nodes
            .iter()
            .any(|n| n["role"] == "container" && n["id"] == "virtual-list")
    );
    let repeated = full(reader.tree_with_containers_since(&limited));
    assert!(repeated.partial && repeated.nodes == limited.nodes);
    assert_eq!(repeated.revision, limited.revision);
    tap(&mut driver, &plain, "budget");
    let restored = full(reader.tree_with_containers_since(&limited));
    check_group(&plain, &restored, "group-renamed");
    assert_eq!(restored.revision, renamed.revision);
}
