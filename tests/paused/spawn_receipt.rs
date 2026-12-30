//! The observer owns the launch interruption and the independent kernel
//! witness. All receipt, lifecycle and effect checks use public SDK calls.

use super::recovery::reconcile_until_closed;
use super::*;

fn observer() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/spawn_observer.py")
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn lost_reply_after_short_lived_exec() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("private-state");
    let options = appsim::LaunchOptions {
        offline: Some(true),
        ..Default::default()
    };
    let other = client(root.path());
    let path = app("swift-uikit");
    let build = other.inspect(&path).unwrap().build;
    let target = other
        .launch_with_options(&path, &build, "sibling", &other.reserve().unwrap(), options)
        .unwrap();
    let sibling = Managed(&other, target);
    wait(&other, &sibling.1, true);
    let mut ui = other.connect(&sibling.1).unwrap();
    let initial = ui.tree().unwrap();
    let (x, y) = center(&initial, "increment");
    ui.tap(&other.reserve().unwrap(), &initial.geometry, x, y)
        .unwrap();
    let mut check_sibling = || {
        assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
        assert_eq!(counter(&ui.tree().unwrap()), "1");
    };
    check_sibling();

    let secret = credential();
    let fresh =
        || Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone()).with_root(&state);
    let interrupted = Client::new(observer(), secret.clone()).with_root(&state);
    let owner = fresh();
    let path = app("exit-on-start");
    let build = owner.inspect(&path).unwrap().build;
    let ticket = owner.reserve().unwrap();
    let launch =
        |sdk: &Client, name: &str| sdk.launch_with_options(&path, &build, name, &ticket, options);
    let stopping = Barrier::new(root.path(), "stopping");
    let lost = launch(&interrupted, "short");
    let guard = Barrier::new(root.path(), "pre-publication");
    let receipt = fresh().operation(&ticket).unwrap();
    // Release the supervisor before Managed attempts cleanup during unwind.
    let (run, stopping) = (Managed(&owner, receipt.target().unwrap()), stopping);
    stopping.reached();
    assert_eq!(lost.unwrap_err().0, "outcome_unknown");
    assert_eq!(receipt.state, OperationState::Dispatching);
    assert!(receipt.result.is_none());
    assert!(fresh().reconcile(&run.1).unwrap().held);

    let barrier = std::sync::Barrier::new(2);
    thread::scope(|scope| {
        let retry = || {
            let sdk = fresh();
            barrier.wait();
            launch(&sdk, "short").unwrap()
        };
        let a = scope.spawn(retry);
        let b = scope.spawn(retry);
        assert_eq!(a.join().unwrap(), run.1);
        assert_eq!(b.join().unwrap(), run.1);
    });
    assert_eq!(launch(&fresh(), "changed").unwrap_err().0, "conflict");
    let pending = fresh().operation(&ticket).unwrap();
    assert_eq!(pending.target().unwrap(), run.1);
    assert_eq!(pending.state, OperationState::Dispatching);
    check_sibling();

    drop(stopping);
    let (a, b) = thread::scope(|scope| {
        let recover = || {
            let sdk = fresh();
            barrier.wait();
            reconcile_until_closed(&sdk, &run.1)
        };
        let first = scope.spawn(recover);
        let second = scope.spawn(recover);
        (first.join().unwrap(), second.join().unwrap())
    });
    assert!(a.confirmed_ms.is_some());
    assert_eq!(a.confirmed_ms, b.confirmed_ms);
    assert_eq!(a.exit, b.exit);
    for status in [a, b] {
        assert_eq!(status.target, run.1);
        assert_eq!(status.storage, "retained");
        assert_eq!(status.last_stage.as_deref(), Some("starting"));
        assert!(status.spawned_ms.is_some() && status.interactive_ms.is_none());
        assert_eq!(status.exit_kind.as_deref(), Some("nonzero"));
        assert_eq!(status.exit.unwrap()["code"], 23);
    }
    let list = fresh().manage(None, "list", "", json!({})).unwrap();
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(list[0]["generation"], run.1.generation);
    let terminal = fresh().operation(&ticket).unwrap();
    assert_eq!(terminal.target().unwrap(), run.1);
    assert_eq!(terminal.state, OperationState::Unknown);
    assert!(terminal.result.is_none());
    let target = run.1.clone();
    drop(run);

    // Disposal frees the name. A late duplicate must still refer to the
    // original generation without starting another short-lived app.
    assert_eq!(launch(&fresh(), "short").unwrap(), target);
    assert_eq!(
        fresh().manage(None, "list", "", json!({})).unwrap(),
        json!([])
    );
    let verified = Command::new(observer())
        .env("APPSIM_RUST_ROOT", &state)
        .args(["verify", &target.instance, &target.generation])
        .stdin(Stdio::null())
        .status()
        .unwrap();
    assert!(
        verified.success(),
        "missing or inconsistent execution witness"
    );
    drop(guard);
    check_sibling();
}
