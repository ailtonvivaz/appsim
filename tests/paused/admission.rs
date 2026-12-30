//! Lose the management process at a precise launch boundary. Only the test
//! observer can interrupt its own child or inspect the test registry.

use super::*;

fn observer() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/request_observer.py")
}

pub(super) fn observe(state: &Path, target: &Target, step: &str) {
    let status = Command::new(observer())
        .env("APPSIM_RUST_ROOT", state)
        .args([step, &target.instance, &target.generation])
        .stdin(Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "request observer failed during {step}");
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn request_loss_before_and_after_admission_recovers_one_attempt() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("private-state");
    let other = client(root.path());
    let sibling = start(&other, "sibling");
    wait(&other, &sibling.1, true);
    let mut independent = other.connect(&sibling.1).unwrap();
    let initial = independent.tree().unwrap();
    let (x, y) = center(&initial, "increment");
    independent
        .tap(&other.reserve().unwrap(), &initial.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&independent.tree().unwrap()), "1");

    let secret = credential();
    let reconnect =
        || Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone()).with_root(&state);
    let interrupted = Client::new(observer(), secret.clone()).with_root(&state);
    let path = app("swift-uikit");
    let build = reconnect().inspect(&path).unwrap().build;
    for point in ["before-commit", "admitted", "launch-reply"] {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let ticket = reconnect().reserve().unwrap();
        fs::write(state.join("request-pause"), point).unwrap();
        let result = interrupted.launch(&path, &build, "reusable", &ticket);
        assert!(
            state.join(format!("interrupted-{point}")).is_file(),
            "observer missed {point}"
        );
        assert_eq!(result.unwrap_err().0, "outcome_unknown");

        let owner = reconnect();
        let op = owner.operation(&ticket).unwrap();
        if point == "before-commit" {
            assert_eq!(op.state, OperationState::Reserved);
            assert!(op.target().is_none());
            assert_eq!(
                owner.cancel(&ticket).unwrap().state,
                OperationState::Canceled
            );
        } else {
            let run = Managed(&owner, op.target().unwrap());
            assert_eq!(op.state, OperationState::Dispatching);
            if point == "admitted" {
                let status = owner.reconcile(&run.1).unwrap();
                assert_eq!(status.stage, "exited");
                assert_eq!(status.cleanup, "complete");
                assert!(status.spawned_ms.is_none() && status.interactive_ms.is_none());
                observe(&state, &run.1, "never-started");
                assert_eq!(
                    owner.launch(&path, &build, "reusable", &ticket).unwrap(),
                    run.1
                );
            } else {
                wait(&owner, &run.1, true);
                observe(&state, &run.1, "remember");
                // Race two independent recoveries after losing the real CLI,
                // while the originally admitted supervisor still owns the app.
                let barrier = std::sync::Barrier::new(2);
                thread::scope(|scope| {
                    let retry = || {
                        let fresh = reconnect();
                        barrier.wait();
                        fresh.launch(&path, &build, "reusable", &ticket).unwrap()
                    };
                    let a = scope.spawn(retry);
                    let b = scope.spawn(retry);
                    assert_eq!(a.join().unwrap(), run.1);
                    assert_eq!(b.join().unwrap(), run.1);
                });
                assert_eq!(
                    owner
                        .launch(&path, &build, "changed", &ticket)
                        .unwrap_err()
                        .0,
                    "conflict"
                );
                assert_eq!(
                    counter(&owner.connect(&run.1).unwrap().tree().unwrap()),
                    "0"
                );
                observe(&state, &run.1, "compare");
                owner.stop(&run.1).unwrap();
                wait(&owner, &run.1, false);
            }
            let list = owner.manage(None, "list", "", json!({})).unwrap();
            assert_eq!(list.as_array().unwrap().len(), 1);
            assert_eq!(list[0]["generation"], run.1.generation);
            assert_eq!(
                owner.operation(&ticket).unwrap().state,
                OperationState::Unknown
            );
            observe(&state, &run.1, "gone");
        }
        // The same name can be reused after rollback or confirmed disposal.
        assert_eq!(
            owner.manage(None, "list", "", json!({})).unwrap(),
            json!([])
        );
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
    }
}
