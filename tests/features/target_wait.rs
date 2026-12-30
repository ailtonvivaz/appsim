//! Wait for one control independently of activity elsewhere on the screen.
use super::*;

#[test]
#[ignore = "requires APPSIM_CLI and the transitions fixture"]
fn a_reader_finds_actionable_targets_after_presentation_and_dismissal() {
    let run = Run::start(
        "transitions/Counter.app",
        LaunchOptions {
            offline: Some(true),
            ..Default::default()
        },
    );
    run.wait(true);
    let reader = run.owner.grant(&run.target, "observer").unwrap();
    let mut observer = reader.connect(&run.target).unwrap();
    let mut driver = run.owner.connect(&run.target).unwrap();
    let timeout = Duration::from_secs(4);
    let open = run.ticket();
    let apply = run.ticket();

    // Observe immediately after each dispatch. The sheet's final layout can
    // already be visible to accessibility before it receives touches.
    let menu = observer.wait_for_target("medium", timeout).unwrap();
    dispatched(driver.tap(&open, &menu.geometry, menu.x, menu.y));
    let confirm = observer.wait_for_target("confirm", timeout).unwrap();
    let sheet = observer.tree().unwrap();
    assert!(!sheet.transitioning && !sheet.partial);
    assert_eq!((confirm.x, confirm.y), center(&sheet, "confirm"));
    assert!(
        sheet
            .nodes
            .iter()
            .any(|n| n["id"] == "pending" && n["label"] == "0")
    );
    dispatched(driver.tap(&apply, &confirm.geometry, confirm.x, confirm.y));

    let restored = observer.wait_for_target("medium", timeout).unwrap();
    let ready = observer.tree().unwrap();
    assert!(!ready.transitioning && !ready.partial);
    assert_eq!((restored.x, restored.y), center(&ready, "medium"));
    assert!(ready.nodes.iter().all(|n| n["id"] != "confirm"));
    assert!(
        ready
            .nodes
            .iter()
            .any(|n| n["id"] == "count" && n["label"] == "1")
    );
    assert_eq!(
        run.owner.operation(&apply).unwrap().state,
        OperationState::Complete
    );
}

#[test]
#[ignore = "requires APPSIM_CLI and the target-wait fixture"]
fn a_reader_observes_a_unique_stable_target_before_the_driver_taps_once() {
    let run = Run::start(
        "target-wait/Counter.app",
        LaunchOptions {
            offline: Some(true),
            ..Default::default()
        },
    );
    run.wait(true);
    let reader = run.owner.grant(&run.target, "observer").unwrap();
    let mut observer = reader.connect(&run.target).unwrap();
    let mut ui = run.owner.connect(&run.target).unwrap();
    let label = |tree: &Tree, name: &str| {
        tree.nodes.iter().find(|node| node["id"] == name).unwrap()["label"]
            .as_str()
            .unwrap()
            .to_owned()
    };

    let first = observer.tree().unwrap();
    assert_eq!(label(&first, "phase"), "idle");
    assert_eq!(
        first
            .nodes
            .iter()
            .filter(|n| n["id"] == "duplicate")
            .count(),
        2
    );
    for id in ["target", "duplicate"] {
        let error = observer
            .wait_for_target(id, Duration::from_millis(320))
            .unwrap_err();
        assert_eq!(error.0, "deadline");
    }
    let before = ui.tree().unwrap();
    assert_eq!(label(&before, "effects"), "0");
    assert_ne!(label(&before, "pulse"), label(&first, "pulse"));

    let start = observer
        .wait_for_target("start", Duration::from_secs(3))
        .unwrap();
    dispatched(ui.tap(&run.ticket(), &start.geometry, start.x, start.y));
    let target = observer
        .wait_for_target("target", Duration::from_secs(6))
        .unwrap();
    let ready = ui.tree().unwrap();
    assert_eq!(label(&ready, "phase"), "ready");
    assert_ne!(label(&ready, "pulse"), label(&before, "pulse"));
    assert_eq!(label(&ready, "effects"), "0");
    assert_eq!((target.x, target.y), center(&ready, "target"));

    let ticket = run.ticket();
    dispatched(ui.tap(&ticket, &target.geometry, target.x, target.y));
    await_label(&mut observer, "effects", "1");
    assert_eq!(
        run.owner.operation(&ticket).unwrap().state,
        OperationState::Complete
    );
    thread::sleep(Duration::from_millis(180));
    let result = ui.tree().unwrap();
    assert_eq!(label(&result, "effects"), "1");
    assert_eq!(label(&result, "early"), "0");
}

#[test]
#[ignore = "requires APPSIM_CLI and the scroll-settle fixture"]
fn scrolling_delays_only_the_target_inside_the_scroll_view() {
    fn node<'a>(tree: &'a Tree, id: &str) -> &'a serde_json::Value {
        tree.nodes.iter().find(|n| n["id"] == id).unwrap()
    }

    let run = Run::start(
        "scroll-settle/Counter.app",
        LaunchOptions {
            offline: Some(true),
            ..Default::default()
        },
    );
    run.wait(true);
    let reader = run.owner.grant(&run.target, "observer").unwrap();
    let mut observer = reader.connect(&run.target).unwrap();
    let mut driver = run.owner.connect(&run.target).unwrap();
    let mut tap = |point: appsim::ReadyTarget| {
        dispatched(driver.tap(&run.ticket(), &point.geometry, point.x, point.y));
    };
    let timeout = Duration::from_secs(4);
    tap(observer.wait_for_target("hold", timeout).unwrap());
    let held = observer.tree().unwrap();
    assert!(held.scrolling && !held.partial);
    assert_eq!(node(&held, "target")["scrolling"], true);
    assert_ne!(node(&held, "peer")["scrolling"], true);
    assert_eq!(node(&held, "accepted")["label"], "0");
    assert_eq!(node(&held, "peer-count")["label"], "0");
    for flag in ["disabled", "covered", "offscreen"] {
        assert_ne!(node(&held, "target")[flag], true);
    }

    // The target's frame never moves. Waiting for identical frames alone
    // would accept it while UIKit can still consume the contact.
    let error = observer
        .wait_for_target("target", Duration::from_millis(360))
        .unwrap_err();
    assert_eq!(error.0, "deadline");
    tap(observer.wait_for_target("peer", timeout).unwrap());
    await_label(&mut observer, "peer-count", "1");
    assert!(observer.tree().unwrap().scrolling);

    tap(observer.wait_for_target("coast", timeout).unwrap());
    let target = observer.wait_for_target("target", timeout).unwrap();
    let ready = observer.tree().unwrap();
    assert!(!ready.scrolling);
    assert_ne!(node(&ready, "target")["scrolling"], true);
    assert_eq!(node(&ready, "accepted")["label"], "0");
    assert_eq!((target.x, target.y), center(&held, "target"));
    assert_eq!((target.x, target.y), center(&ready, "target"));
    tap(target);
    await_label(&mut observer, "accepted", "1");
    assert_eq!(node(&observer.tree().unwrap(), "peer-count")["label"], "1");
}
