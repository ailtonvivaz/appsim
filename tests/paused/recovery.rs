//! Match the process-loss schedule of the standalone protocol harness.
//! The observer alone can read the test registry and interrupt test processes.
//! The clients get no PID, registry contents or control credentials from it.

use super::*;

pub(super) fn observe(root: &Path, run: &Managed<'_>, point: &str, step: &str) {
    let status = Command::new("python3")
        .arg("-I")
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/observer.py"))
        .arg(root.join("private-state"))
        .args([&run.1.instance, &run.1.generation, point, step])
        .stdin(Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "{point}: observer failed during {step}");
}

pub(super) fn reconcile_until_closed(client: &Client, target: &Target) -> appsim::Status {
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        match client.reconcile(target) {
            Ok(status) if status.stage == "exited" && status.cleanup == "complete" => {
                return status;
            }
            Ok(_) => {}
            Err(error) if matches!(error.0.as_str(), "busy" | "cleanup_blocked") => {}
            Err(error) => panic!("unexpected recovery error: {error}"),
        }
        assert!(Instant::now() < deadline, "recovery did not converge");
        thread::sleep(Duration::from_millis(40));
    }
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn separate_owner_survives_a_neighbor_lost_at_each_launch_boundary() {
    let root = tempfile::tempdir().unwrap();
    let owner = client(root.path());
    let other = client(root.path());
    let sibling = start(&other, "unrelated");
    wait(&other, &sibling.1, true);
    let mut ui = other.connect(&sibling.1).unwrap();
    let initial = ui.tree().unwrap();
    let (x, y) = center(&initial, "increment");
    ui.tap(&other.reserve().unwrap(), &initial.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&ui.tree().unwrap()), "1");
    for point in ["signing", "pre-publication", "pre-release", "released"] {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let gate = Barrier::new(root.path(), point);
        let run = start(&owner, point);
        gate.reached();
        observe(root.path(), &run, point, "interrupt");
        drop(gate);
        let result = reconcile_until_closed(&owner, &run.1);
        assert_eq!(result.target, run.1);
        assert!(result.interactive_ms.is_none());
        observe(root.path(), &run, point, "check-exit");
        assert_eq!(counter(&ui.tree().unwrap()), "1");
        assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
    }
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn recovery_race_after_supervisor_loss_during_stop() {
    let root = tempfile::tempdir().unwrap();
    let owner = client(root.path());
    let other = client(root.path());
    let sibling = start(&other, "sibling");
    wait(&other, &sibling.1, true);
    let mut ui = other.connect(&sibling.1).unwrap();
    let run = start(&owner, "stop");
    wait(&owner, &run.1, true);
    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
    let gate = Barrier::new(root.path(), "stopping");
    assert_eq!(owner.stop(&run.1).unwrap()["accepted"], true);
    gate.reached();
    observe(root.path(), &run, "stopping", "interrupt");
    drop(gate);
    let barrier = std::sync::Barrier::new(2);
    let (a, b) = thread::scope(|racers| {
        let recover = || {
            barrier.wait();
            reconcile_until_closed(&owner, &run.1)
        };
        let first = racers.spawn(recover);
        let second = racers.spawn(recover);
        (first.join().unwrap(), second.join().unwrap())
    });
    assert_eq!(a.target, b.target);
    assert_eq!(a.confirmed_ms, b.confirmed_ms);
    assert!(a.confirmed_ms.is_some());
    assert_eq!(a.exit, b.exit);
    observe(root.path(), &run, "stopping", "check-exit");
    assert_eq!(counter(&ui.tree().unwrap()), "0");
}
