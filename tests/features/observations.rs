//! Conditional observations and video with an external engine.
use super::*;
use appsim::TreeUpdate;
use serde_json::json;

fn stable(ui: &mut Control) -> Tree {
    assert_eq!(
        ui.call("settle", "", json!({"quiet_ms": 150})).unwrap()["stable"],
        true
    );
    let tree = ui.tree().unwrap();
    assert!(!tree.partial);
    tree
}

fn unchanged(ui: &mut Control, previous: &Tree) -> u64 {
    let TreeUpdate::Unchanged { revision, sequence } = ui.tree_since(previous).unwrap() else {
        panic!("expected matching observation");
    };
    let full = ui.tree().unwrap();
    assert_eq!(revision, full.revision);
    assert_eq!(full.nodes, previous.nodes);
    assert_eq!(full.geometry.revision, previous.geometry.revision);
    sequence
}

#[test]
#[ignore = "requires APPSIM_CLI and the Swift UIKit counter"]
fn conditional_observer_refreshes_after_a_missed_edit_and_a_relaunch() {
    let mut run = Run::start("swift-uikit/Counter.app", LaunchOptions::default());
    run.wait(true);
    let owner = &run.owner;
    let mut driver = owner.connect(&run.target).unwrap();
    let viewer = owner.grant(&run.target, "observer").unwrap();
    let initial = stable(&mut driver);
    let before = unchanged(&mut viewer.connect(&run.target).unwrap(), &initial);

    // The observer is disconnected for this edit. Geometry stays the same.
    let (x, y) = center(&initial, "increment");
    dispatched(driver.tap(&run.ticket(), &initial.geometry, x, y));
    let edited = stable(&mut driver);
    assert!(
        edited
            .nodes
            .iter()
            .any(|n| n["id"] == "count" && n["label"] == "1")
    );
    assert_eq!(edited.geometry.revision, initial.geometry.revision);
    assert_ne!(edited.revision, initial.revision);
    let mut reader = viewer.connect(&run.target).unwrap();
    let TreeUpdate::Full { tree, sequence } = reader.tree_since(&initial).unwrap() else {
        panic!("missed edit");
    };
    assert_eq!(tree.nodes, edited.nodes);
    assert_eq!(tree.revision, edited.revision);
    assert!(before < sequence && sequence < unchanged(&mut reader, &tree));
    drop(reader);
    drop(driver);

    let old = run.target.clone();
    run.restart(LaunchOptions::default());
    assert_eq!(run.target.instance, old.instance);
    assert_ne!(run.target.generation, old.generation);
    let mut fresh = run.owner.connect(&run.target).unwrap();
    let restored = stable(&mut fresh);
    assert_eq!(restored.nodes, initial.nodes);
    assert_ne!(restored.revision, initial.revision);
    assert!(matches!(fresh.tree_since(&initial).unwrap(),
        TreeUpdate::Full { tree, .. } if tree.revision == restored.revision && tree.nodes == restored.nodes));
}

#[test]
#[ignore = "requires APPSIM_CLI and the local web fixture"]
fn matching_partial_snapshot_still_returns_nodes() {
    let run = Run::start("web/Counter.app", LaunchOptions::default());
    run.wait(true);
    let mut ui = run.owner.connect(&run.target).unwrap();
    let deadline = Instant::now() + Duration::from_secs(12);
    let previous = loop {
        let tree = ui.tree().unwrap();
        if tree
            .nodes
            .iter()
            .any(|n| n["id"] == "web-status" && n["label"] == "Ready")
            && tree.nodes.iter().any(|n| n["id"] == "web-title")
        {
            break tree;
        }
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(50));
    };
    assert!(previous.partial);
    drop(ui);
    let mut reader = run.owner.connect(&run.target).unwrap();
    let TreeUpdate::Full { tree, .. } = reader.tree_since(&previous).unwrap() else {
        panic!("incomplete coverage reused");
    };
    assert!(tree.partial);
    assert_eq!(tree.revision, previous.revision);
    assert_eq!(tree.nodes, previous.nodes);
}

fn first_frame(video: &mut appsim::VideoStream) -> f64 {
    let frame = video
        .next_frame(Duration::from_secs(5))
        .unwrap()
        .expect("no keyframe");
    assert!(frame.keyframe);
    assert!(frame.bytes.starts_with(&[0, 0, 0, 1]));
    for kind in [7, 8, 5] {
        assert!(
            frame
                .bytes
                .windows(5)
                .any(|w| w[..4] == [0, 0, 0, 1] && w[4] & 31 == kind),
            "missing parameter sets or intra-coded picture"
        );
    }
    frame.captured_seconds
}

#[test]
#[ignore = "requires APPSIM_CLI, VideoToolbox and the Swift UIKit fixture"]
fn observer_video_is_independent_of_control_renewal_and_stop() {
    let options = LaunchOptions {
        offline: Some(true),
        profile: Some(PhoneProfile::Phone15Pro),
        ..Default::default()
    };
    let run = Run::start("swift-uikit/Counter.app", options);
    run.wait(true);
    let mut driver = run.owner.connect(&run.target).unwrap();
    let viewer = run.owner.grant(&run.target, "observer").unwrap();
    let mut read = viewer.connect(&run.target).unwrap();
    for (rate, scale) in [(0, 1), (61, 1), (30, 0), (30, 4)] {
        assert!(matches!(read.video(rate, scale), Err(e) if e.0 == "invalid_request"));
    }
    assert_eq!(
        read.call("stream", "", json!({})).unwrap_err().0,
        "unsupported"
    );
    let idle = read.stream_status().unwrap();
    assert_eq!(idle.state, appsim::StreamState::Idle);
    assert_eq!((idle.subscription, idle.frames, idle.keyframes), (0, 0, 0));
    let mut video = read.video(30, 3).unwrap();
    assert_eq!(video.info().pixels, [1178, 2556]);
    assert_eq!(video.info().points, [393., 852.]);
    assert!(matches!(video.next_frame(Duration::ZERO), Err(e) if e.0 == "invalid_request"));
    let stamp = first_frame(&mut video);
    let active = read.stream_status().unwrap();
    assert_eq!(active.state, appsim::StreamState::Running);
    assert_eq!(active.subscription, 1);
    assert!(active.keyframes > 0);
    let initial = stable(&mut read);
    let (x, y) = center(&initial, "increment");
    dispatched(driver.tap(&run.ticket(), &initial.geometry, x, y));
    await_label(&mut read, "count", "1");
    assert!(
        video
            .next_frame(Duration::from_secs(4))
            .unwrap()
            .unwrap()
            .captured_seconds
            > stamp
    );
    drop(video);
    dispatched(driver.rotate(&run.ticket(), Orientation::Landscape));
    let deadline = Instant::now() + Duration::from_secs(4);
    while read.surface().unwrap().geometry.width != 852. {
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(40));
    }
    assert!(matches!(
        run.owner.renew(&run.target, &run.ticket()).unwrap(),
        Submission::New(_)
    ));
    let mut again = read.video(12, 1).unwrap();
    assert_eq!(again.info().pixels, [852, 392]);
    assert!(first_frame(&mut again) > stamp);
    assert_eq!(read.stream_status().unwrap().subscription, 2);
    drop(read);
    drop(driver);
    run.owner.stop(&run.target).unwrap();
    run.wait(false);
    let end = Instant::now() + Duration::from_secs(5);
    loop {
        assert!(Instant::now() < end, "no EOF after stop");
        if let Err(e) = again.next_frame(Duration::from_millis(250)) {
            assert_eq!(e.0, "disconnected");
            break;
        }
    }
    assert!(matches!(again.next_frame(Duration::from_millis(30)), Err(e) if e.0 == "disconnected"));
}
