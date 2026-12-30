//! Interrupt the request responsible for disposal, then interrupt its recovery.
//! The test observer alone can inspect storage and signal a direct child.
use super::*;

fn observer() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/disposal_observer.py")
}

fn interrupt(
    root: &Path,
    target: &Target,
    point: &str,
    send: impl FnOnce() -> ClientError + Send,
    while_paused: impl FnOnce(),
) -> ClientError {
    let state = root.join("private-state");
    let gate = Barrier::new(root, "disposal-observer");
    fs::write(
        state.join("disposal-pause"),
        json!({"point":point,"target":target}).to_string(),
    )
    .unwrap();
    let result = thread::scope(|scope| {
        let pending = scope.spawn(send);
        gate.reached();
        while_paused();
        drop(gate);
        pending.join().unwrap()
    });
    // A disconnected adapter alone cannot prove that the intended process died.
    fs::remove_file(state.join("disposal-interrupted")).expect("interruption unconfirmed");
    result
}

fn recover(client: &Client, target: &Target) -> appsim::Status {
    let until = Instant::now() + Duration::from_secs(8);
    loop {
        match client.reconcile(target) {
            Ok(status) if status.storage == "disposed" => return status,
            Ok(status) => assert_eq!(status.storage, "disposing"),
            Err(error) => assert_eq!(error.0, "busy"),
        }
        assert!(Instant::now() < until, "disposal did not converge");
        thread::sleep(Duration::from_millis(30));
    }
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn interrupted_disposal_survives_a_second_loss_and_competing_reconcilers() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("private-state");
    let other = client(root.path());
    let sibling = start(&other, "sibling");
    wait(&other, &sibling.1, true);
    let mut independent = other.connect(&sibling.1).unwrap();
    let tree = independent.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    independent
        .tap(&other.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&independent.tree().unwrap()), "1");

    let secret = credential();
    let fresh =
        || Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone()).with_root(&state);
    let owner = fresh();
    let interrupted = Client::new(observer(), secret.clone()).with_root(&state);
    // After the directory is gone only the final publication remains.
    for (initial, second) in [
        ("disposing", Some("trashed")),
        ("trashed", Some("removing")),
        ("removing", Some("removed")),
        ("removed", None),
    ] {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        // Reusing this name also checks the previous disposal released it.
        let run = start(&owner, "disposable");
        wait(&owner, &run.1, true);
        owner.stop(&run.1).unwrap();
        let stopped = wait(&owner, &run.1, false);
        assert_eq!(stopped.cleanup, "complete");
        assert_eq!(stopped.storage, "retained");
        let disposer = interrupted.grant(&run.1, "dispose").unwrap();
        let ticket = disposer.reserve().unwrap();

        let mut check_holder = || {
            let reply = fresh()
                .manage(Some(&run.1), "reconcile", "", json!({}))
                .unwrap();
            assert_eq!(reply["held"], true);
            assert_eq!(reply["storage"], "disposing");
            assert_eq!(reply["generation"], run.1.generation);
            assert_eq!(counter(&independent.tree().unwrap()), "1");
        };
        let failure = interrupt(
            root.path(),
            &run.1,
            initial,
            || disposer.dispose(&run.1, &ticket).unwrap_err(),
            &mut check_holder,
        );
        assert_eq!(failure.0, "outcome_unknown");
        if let Some(next) = second {
            let failure = interrupt(
                root.path(),
                &run.1,
                next,
                || interrupted.reconcile(&run.1).unwrap_err(),
                &mut check_holder,
            );
            assert_eq!(failure.0, "disconnected");
        }
        assert_eq!(
            disposer.operation(&ticket).unwrap().state,
            OperationState::Dispatching
        );
        assert_eq!(owner.status(&run.1).unwrap().storage, "disposing");

        let barrier = std::sync::Barrier::new(2);
        let reports = thread::scope(|scope| {
            let race = || {
                let sdk = fresh();
                barrier.wait();
                recover(&sdk, &run.1)
            };
            let a = scope.spawn(race);
            let b = scope.spawn(race);
            [a.join().unwrap(), b.join().unwrap()]
        });
        for status in reports {
            assert_eq!(status.target, run.1);
            assert_eq!(status.stage, "exited");
            assert_eq!(status.cleanup, "complete");
            assert_eq!(status.confirmed_ms, stopped.confirmed_ms);
            assert_eq!(status.exit, stopped.exit);
        }
        let receipt = disposer.operation(&ticket).unwrap();
        assert_eq!(receipt.state, OperationState::Complete);
        assert_eq!(receipt.target().as_ref(), Some(&run.1));
        assert_eq!(receipt.result.unwrap()["value"]["storage"], "disposed");
        assert!(matches!(
            disposer.dispose(&run.1,&ticket),
            Ok(Submission::Prior(op)) if op.state == OperationState::Complete
        ));
        assert_eq!(
            owner.manage(None, "list", "", json!({})).unwrap(),
            json!([])
        );
        let verified = Command::new(observer())
            .env("APPSIM_RUST_ROOT", &state)
            .args(["verify", &run.1.instance, &run.1.generation])
            .stdin(Stdio::null())
            .status()
            .unwrap();
        assert!(verified.success(), "unexpected residue after {initial}");
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
    }
}
