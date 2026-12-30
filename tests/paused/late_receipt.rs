//! Deliver a real tap failure while the replacement's launch is still pending.
use super::admission::observe;
use super::recovery::reconcile_until_closed;
use super::*;

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn late_tap_failure_cannot_complete_a_replacement_launch() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("private-state");
    let other = client(root.path());
    let sibling = start(&other, "sibling");
    let initial = wait(&other, &sibling.1, true);
    let mut independent = other.connect(&sibling.1).unwrap();
    let tree = independent.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    independent
        .tap(&other.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&independent.tree().unwrap()), "1");

    let secret = credential();
    let reconnect =
        || Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone()).with_root(&state);
    let owner = reconnect();
    let path = app("exit-on-tap");
    let build = owner.inspect(&path).unwrap().build;
    let options = appsim::LaunchOptions {
        offline: Some(true),
        ..Default::default()
    };
    let mut run = Managed(
        &owner,
        owner
            .launch_with_options(&path, &build, "late", &owner.reserve().unwrap(), options)
            .unwrap(),
    );
    let old = run.1.clone();
    let ready = wait(&owner, &old, true);
    let mut original = owner.connect(&old).unwrap();
    let tree = original.tree().unwrap();
    assert_eq!(counter(&tree), "0");
    let (x, y) = center(&tree, "increment");
    let ticket = owner.reserve().unwrap();
    let replacement = owner.reserve().unwrap();
    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();

    let (closed, receipt) = thread::scope(|scope| {
        let late = Barrier::new(root.path(), "late-reply");
        let dispatch = Barrier::new(root.path(), "dispatching");
        let deadline = Instant::now() + Duration::from_millis(appsim::wire::MAX_TIMEOUT + 1_000);
        let tap = scope.spawn(|| original.tap(&ticket, &tree.geometry, x, y));
        dispatch.reached();
        let fresh = reconnect();
        let action = fresh.operation(&ticket).unwrap();
        assert_eq!(action.state, OperationState::Dispatching);
        assert_eq!(action.target().as_ref(), Some(&old));
        drop(dispatch);

        late.reached();
        let closed = reconcile_until_closed(&fresh, &old);
        assert_eq!(closed.interactive_ms, ready.interactive_ms);
        assert_eq!(closed.last_stage.as_deref(), Some("running"));
        assert_eq!(closed.exit_kind.as_deref(), Some("nonzero"));
        assert_eq!(closed.exit.as_ref().unwrap()["code"], 24);
        assert_eq!(closed.storage, "retained");
        observe(&state, &old, "gone");
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        let receipt = fresh.operation(&ticket).unwrap();
        assert_eq!(receipt.state, OperationState::Unknown);
        assert_eq!(receipt.target().as_ref(), Some(&old));

        // The launcher owns the cleanup target even if an assertion unwinds
        // before the coordinator can join it.
        let gate = Barrier::new(root.path(), "launch-reply");
        let launch = scope.spawn(|| {
            run.1 = reconnect()
                .relaunch(&old, &path, &build, &replacement)
                .unwrap();
            run.1.clone()
        });
        gate.reached();
        let pending = fresh.operation(&replacement).unwrap();
        let next = pending.target().unwrap();
        assert_eq!(old.instance, next.instance);
        assert_ne!(old.generation, next.generation);
        assert_eq!(pending.state, OperationState::Dispatching);
        assert!(pending.result.is_none() && !tap.is_finished());
        drop(late);
        assert_eq!(tap.join().unwrap().unwrap_err().0, "outcome_unknown");
        assert!(Instant::now() < deadline);
        let still = fresh.operation(&replacement).unwrap();
        assert_eq!(still.target().as_ref(), Some(&next));
        assert_eq!(still.state, OperationState::Dispatching);
        assert!(still.result.is_none() && !launch.is_finished());
        drop(gate);
        assert_eq!(launch.join().unwrap(), next);
        (closed, receipt)
    });

    // A lost or misbound reply would also yield outcome_unknown, but the
    // SDK would have closed this channel and could not send another read.
    assert_eq!(original.tree().unwrap_err().0, "stale_generation");
    let fresh = reconnect();
    let launch = fresh.operation(&replacement).unwrap();
    assert_eq!(launch.state, OperationState::Complete);
    assert_eq!(launch.target().as_ref(), Some(&run.1));
    assert_eq!(launch.result.unwrap()["value"], json!(run.1));
    let archived = fresh.manage(Some(&old), "previous", "", json!({})).unwrap();
    assert_eq!(archived["confirmed_ms"], closed.confirmed_ms.unwrap());
    assert_eq!(archived["exit"]["code"], 24);
    wait(&fresh, &run.1, true);
    observe(&state, &run.1, "remember");
    let mut current = fresh.connect(&run.1).unwrap();
    let live = current.tree().unwrap();
    let (x, y) = center(&live, "increment");
    assert_eq!(
        current.tap(&ticket, &live.geometry, x, y).unwrap_err().0,
        "conflict"
    );
    let (x, y) = center(&live, "inert");
    assert!(
        matches!(current.tap(&fresh.reserve().unwrap(), &live.geometry, x, y), Ok(Submission::New(d)) if d.dispatched)
    );
    assert_eq!(counter(&current.tree().unwrap()), "0");
    let prior = fresh.operation(&ticket).unwrap();
    assert_eq!(prior.state, OperationState::Unknown);
    assert_eq!(prior.target().as_ref(), Some(&old));
    assert_eq!(prior.result, receipt.result);
    observe(&state, &run.1, "compare");
    let retired = run.1.clone();
    drop(current);
    drop(run);
    observe(&state, &retired, "gone");
    let neighbor = other.status(&sibling.1).unwrap();
    assert_eq!(neighbor.health, "interactive");
    assert_eq!(neighbor.interactive_ms, initial.interactive_ms);
    assert_eq!(counter(&independent.tree().unwrap()), "1");
}
