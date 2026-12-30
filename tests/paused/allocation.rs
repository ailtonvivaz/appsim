//! Recover directory publication through fresh SDK clients. Only the observer
//! can inject a failed write, move a test directory or signal a process.
use super::recovery::reconcile_until_closed;
use super::*;
use std::process::Child;

fn script() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/allocation_observer.py")
}

struct Witness(Child);

impl Witness {
    fn new(root: &Path, run: &Target, sibling: &Target, fault: &str) -> Self {
        Self(
            Command::new(script())
                .arg(root)
                .args([
                    &run.instance,
                    &run.generation,
                    &sibling.instance,
                    &sibling.generation,
                    fault,
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        )
    }

    fn during(&mut self, phase: &str, check: impl FnOnce()) {
        let mut event = String::new();
        BufReader::new(self.0.stdout.as_mut().unwrap())
            .read_line(&mut event)
            .unwrap();
        assert_eq!(event.trim_end(), phase);
        check();
        writeln!(self.0.stdin.as_mut().unwrap(), "next").unwrap();
    }
}

impl Drop for Witness {
    fn drop(&mut self) {
        // EOF restores displaced entries before the target's cleanup guard.
        drop(self.0.stdin.take());
        let result = self.0.wait();
        if !thread::panicking() {
            assert!(result.unwrap().success(), "allocation observer failed");
        }
    }
}

fn increment(owner: &Client, run: &Target) -> appsim::Control {
    let mut ui = owner.connect(run).unwrap();
    let initial = ui.tree().unwrap();
    assert_eq!(counter(&initial), "0");
    let (x, y) = center(&initial, "increment");
    ui.tap(&owner.reserve().unwrap(), &initial.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&ui.tree().unwrap()), "1");
    ui
}

fn exercise(faults: &[&str]) {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("private-state");
    let secret = credential();
    let fresh =
        || Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone()).with_root(&state);
    let other = client(root.path());
    let path = app("swift-uikit");
    let build = other.inspect(&path).unwrap().build;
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
    let mut peer = increment(&other, &sibling.1);
    let mut check_sibling = || {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let live = other.status(&sibling.1).unwrap();
        assert_eq!(live.health, "interactive");
        assert_eq!(live.interactive_ms, initial.interactive_ms);
        assert_eq!(counter(&peer.tree().unwrap()), "1");
    };

    for &fault in faults {
        check_sibling();
        let owner = fresh();
        let ticket = owner.reserve().unwrap();
        let rejected = matches!(fault, "storage_id" | "home_id");
        let source = fault.strip_prefix("clone-").map(|point| {
            let source = Managed(&owner, launch(&owner, "source", &owner.reserve().unwrap()));
            wait(&owner, &source.1, true);
            owner.stop(&source.1).unwrap();
            assert_eq!(wait(&owner, &source.1, false).storage, "retained");
            fs::write(
                state.join("allocation-plan"),
                json!({"source":source.1,"point":point}).to_string(),
            )
            .unwrap();
            let interrupted = Client::new(script(), secret.clone()).with_root(&state);
            let options = CloneOptions {
                include_data: true,
                ..Default::default()
            };
            let result = interrupted.clone_instance(&source.1, "subject", options, &ticket);
            assert_eq!(result.unwrap_err().0, "outcome_unknown");
            source
        });
        let (mut run, mut witness) = if rejected {
            // Arm the observer after reservation, before the supervisor exists.
            thread::scope(|scope| {
                let gate = Barrier::new(root.path(), "admitted");
                let pending = scope.spawn(|| launch(&owner, "subject", &ticket));
                gate.reached();
                let op = fresh().operation(&ticket).unwrap();
                assert_eq!(op.state, OperationState::Dispatching);
                let run = Managed(&owner, op.target().unwrap());
                let mut witness = Witness::new(&state, &run.1, &sibling.1, fault);
                witness.during("armed", || drop(gate));
                assert_eq!(pending.join().unwrap(), run.1);
                (run, witness)
            })
        } else if source.is_some() {
            let op = fresh().operation(&ticket).unwrap();
            assert_eq!(op.state, OperationState::Dispatching);
            let run = Managed(&owner, op.target().unwrap());
            let witness = Witness::new(&state, &run.1, &sibling.1, fault);
            (run, witness)
        } else {
            let gate = Barrier::new(root.path(), fault);
            let (run, gate) = (Managed(&owner, launch(&owner, "subject", &ticket)), gate);
            gate.reached();
            let mut witness = Witness::new(&state, &run.1, &sibling.1, fault);
            witness.during("interrupted", || drop(gate));
            (run, witness)
        };

        let clone = source.is_some();
        if !rejected {
            for phase in ["empty", "marked"] {
                witness.during(phase, || {
                    let recovery = fresh();
                    let target = recovery.operation(&ticket).unwrap().target().unwrap();
                    assert_eq!(target, run.1);
                    assert_eq!(
                        recovery.reconcile(&target).unwrap_err().0,
                        "cleanup_blocked"
                    );
                    let status = fresh().status(&target).unwrap();
                    assert_eq!(status.stage, if clone { "cloning" } else { "preparing" });
                    assert_eq!(status.cleanup, "blocked");
                    assert!(status.confirmed_ms.is_none());
                    check_sibling();
                });
            }
        }
        witness.during("recover", || {
            let recovery = fresh();
            let target = recovery.operation(&ticket).unwrap().target().unwrap();
            assert_eq!(target, run.1);
            let closed = reconcile_until_closed(&recovery, &target);
            assert!(closed.spawned_ms.is_none() && closed.channel_ms.is_none());
            assert!(closed.interactive_ms.is_none() && closed.exit.is_none());
            assert!(closed.confirmed_ms.is_some());
            let again = fresh().reconcile(&target).unwrap();
            assert_eq!(again.confirmed_ms, closed.confirmed_ms);
            assert_eq!(again.storage, closed.storage);
            let op = fresh().operation(&ticket).unwrap();
            assert_eq!(op.target().as_ref(), Some(&target));
            if let Some(source) = &source {
                assert_eq!(closed.storage, "disposed");
                assert_eq!(closed.reason.as_deref(), Some("clone_failed"));
                assert_eq!(op.state, OperationState::Rejected);
                assert_eq!(op.result, Some(json!({"error":"canceled"})));
                assert_eq!(fresh().status(&source.1).unwrap().storage, "retained");
            } else {
                assert_eq!(closed.storage, "retained");
                assert_eq!(closed.last_stage.as_deref(), Some("preparing"));
                let reason = if rejected {
                    "conflict"
                } else {
                    "supervisor_lost"
                };
                assert_eq!(closed.reason.as_deref(), Some(reason));
                assert_eq!(op.state, OperationState::Complete);
                assert_eq!(op.result, Some(json!({"value":target})));
                assert_eq!(launch(&fresh(), "subject", &ticket), target);
            }
            check_sibling();
        });
        witness.during("recovered", || {
            if fault == "allocation-recorded" {
                // Only the restored inode can be published and reused.
                let sdk = fresh();
                let next = sdk
                    .relaunch(&run.1, &path, &build, &sdk.reserve().unwrap())
                    .unwrap();
                let old = std::mem::replace(&mut run.1, next);
                assert_eq!(old.instance, run.1.instance);
                assert_ne!(old.generation, run.1.generation);
                assert_eq!(wait(&sdk, &run.1, true).offline, Some(true));
                increment(&sdk, &run.1);
            }
        });
        let target = run.1.clone();
        witness.during("dispose", || {
            if rejected {
                let disposer = fresh().grant(&target, "dispose").unwrap();
                let ticket = disposer.reserve().unwrap();
                assert!(matches!(
                    disposer.dispose(&target, &ticket),
                    Ok(Submission::New(status)) if status.storage == "disposed"
                ));
                let receipt = fresh()
                    .grant(&target, "dispose")
                    .unwrap()
                    .operation(&ticket)
                    .unwrap();
                assert_eq!(receipt.state, OperationState::Complete);
                assert_eq!(receipt.target().as_ref(), Some(&target));
            }
            drop(run);
        });
        drop(witness);
        assert_eq!(fresh().reconcile(&target).unwrap().storage, "disposed");
        drop(source);
        if rejected {
            // Publication failed before any app was started. Its name must be
            // reusable without inheriting any part of the old reservation.
            let sdk = fresh();
            let retry = Managed(&sdk, launch(&sdk, "subject", &sdk.reserve().unwrap()));
            assert_ne!(retry.1.instance, target.instance);
            assert_ne!(retry.1.generation, target.generation);
            assert_eq!(wait(&sdk, &retry.1, true).offline, Some(true));
            increment(&sdk, &retry.1);
        }
        assert_eq!(
            fresh().manage(None, "list", "", json!({})).unwrap(),
            json!([])
        );
        check_sibling();
    }
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn failed_identity_writes_roll_back_the_unpublished_skeleton() {
    exercise(&["storage_id", "home_id"]);
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn unrecorded_or_replaced_staging_directories_require_external_custody() {
    exercise(&["allocation-created", "allocation-recorded"]);
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn interrupted_clone_allocation_preserves_the_source_and_unknown_directories() {
    exercise(&["clone-allocation-created", "clone-allocation-recorded"]);
}
