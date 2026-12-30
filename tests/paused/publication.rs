//! The observer interrupts only a verified supervisor. Both competing owners
//! use the public SDK to recover one attempt without repeating its command.
use super::recovery::reconcile_until_closed;
use super::*;

fn observe(root: &Path, run: &Target, sibling: &Target, point: &str, step: &str) {
    let status = Command::new("python3")
        .args(["-I", "-B"])
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/publication_observer.py"))
        .arg(root.join("private-state"))
        .args([
            &run.instance,
            &run.generation,
            &sibling.instance,
            &sibling.generation,
            point,
            step,
        ])
        .stdin(Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "{point}: observer failed during {step}");
}

fn recover(owner: &Client, target: &Target) -> appsim::Status {
    let barrier = std::sync::Barrier::new(2);
    let (a, b) = thread::scope(|scope| {
        let race = || {
            let client = owner.clone();
            barrier.wait();
            reconcile_until_closed(&client, target)
        };
        let first = scope.spawn(race);
        let second = scope.spawn(race);
        (first.join().unwrap(), second.join().unwrap())
    });
    assert_eq!(&a.target, target);
    assert_eq!(a.target, b.target);
    assert_eq!(a.storage, "retained");
    assert_eq!(a.storage, b.storage);
    assert_eq!(a.reason, b.reason);
    assert_eq!(a.exit, b.exit);
    assert!(a.confirmed_ms.is_some());
    assert_eq!(a.confirmed_ms, b.confirmed_ms);
    a
}

fn increment(client: &Client, ui: &mut appsim::Control) -> String {
    let tree = ui.tree().unwrap();
    assert_eq!(counter(&tree), "0");
    let (x, y) = center(&tree, "increment");
    let ticket = client.reserve().unwrap();
    assert!(matches!(
        ui.tap(&ticket, &tree.geometry, x, y),
        Ok(Submission::New(dispatch)) if dispatch.dispatched
    ));
    assert_eq!(counter(&ui.tree().unwrap()), "1");
    ticket
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn supervisor_loss_during_publication_and_withdrawal_recovers_one_generation() {
    let root = tempfile::tempdir().unwrap();
    let owner = client(root.path());
    let other = client(root.path());
    let path = app("swift-uikit");
    let build = owner.inspect(&path).unwrap().build;
    let launch = |sdk: &Client, name: &str, ticket: &str| {
        let options = appsim::LaunchOptions {
            offline: Some(true),
            ..Default::default()
        };
        sdk.launch_with_options(&path, &build, name, ticket, options)
            .unwrap()
    };
    let sibling = Managed(&other, launch(&other, "sibling", &other.reserve().unwrap()));
    let initial = wait(&other, &sibling.1, true);
    let mut independent = other.connect(&sibling.1).unwrap();
    increment(&other, &mut independent);

    for point in [
        "allocation-recorded",
        "endpoints-recorded",
        "endpoint-removed",
    ] {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let ticket = owner.reserve().unwrap();
        // On unwinding, release the pause before Managed starts cleanup.
        let gate = Barrier::new(root.path(), point);
        let (mut run, gate) = (Managed(&owner, launch(&owner, "reusable", &ticket)), gate);
        let mut tap = None;
        if point == "endpoint-removed" {
            wait(&owner, &run.1, true);
            tap = Some(increment(&owner, &mut owner.connect(&run.1).unwrap()));
            assert_eq!(owner.stop(&run.1).unwrap()["accepted"], true);
        }
        gate.reached();
        let paused = owner.status(&run.1).unwrap();
        assert_eq!(
            paused.stage,
            if tap.is_some() {
                "stopping"
            } else {
                "preparing"
            }
        );
        assert!(paused.confirmed_ms.is_none());
        observe(root.path(), &run.1, &sibling.1, point, "interrupt");
        drop(gate);
        assert!(owner.status(&run.1).unwrap().reconcile_required);
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        let closed = recover(&owner, &run.1);
        assert_eq!(closed.interactive_ms, paused.interactive_ms);
        if let Some(tap) = tap {
            assert_eq!(closed.reason.as_deref(), Some("requested"));
            assert!(closed.interactive_ms.is_some() && closed.stopping_ms.is_some());
            let action = owner.operation(&tap).unwrap();
            assert_eq!(action.state, OperationState::Complete);
            assert_eq!(action.target().as_ref(), Some(&run.1));
        } else {
            assert_eq!(closed.reason.as_deref(), Some("supervisor_lost"));
            assert!(closed.spawned_ms.is_none() && closed.interactive_ms.is_none());
        }
        observe(root.path(), &run.1, &sibling.1, point, "recovered");

        // Only a new, explicit relaunch can create the next generation.
        let next = owner
            .relaunch(&run.1, &path, &build, &owner.reserve().unwrap())
            .unwrap();
        let old = std::mem::replace(&mut run.1, next);
        assert_eq!(old.instance, run.1.instance);
        assert_ne!(old.generation, run.1.generation);
        let original = owner.operation(&ticket).unwrap();
        assert_eq!(original.state, OperationState::Complete);
        assert_eq!(original.target().as_ref(), Some(&old));
        let previous = owner.manage(Some(&old), "previous", "", json!({})).unwrap();
        assert_eq!(previous["confirmed_ms"], closed.confirmed_ms.unwrap());
        assert_eq!(owner.status(&old).unwrap_err().0, "stale_generation");
        assert_eq!(wait(&owner, &run.1, true).offline, Some(true));
        increment(&owner, &mut owner.connect(&run.1).unwrap());
        let retired = run.1.clone();
        drop(run);
        assert_eq!(owner.reconcile(&retired).unwrap().storage, "disposed");
        assert_eq!(
            owner.manage(None, "list", "", json!({})).unwrap(),
            json!([])
        );
        observe(root.path(), &retired, &sibling.1, point, "disposed");
        let live = other.status(&sibling.1).unwrap();
        assert_eq!(live.health, "interactive");
        assert_eq!(live.interactive_ms, initial.interactive_ms);
        assert_eq!(counter(&independent.tree().unwrap()), "1");
    }
}
