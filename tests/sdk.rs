//! Public SDK integration checks. The test runner supplies an independent
//! executable and disposable fixtures. It never opens the engine registry.
use appsim::{
    Client, ClientError, CloneOptions, OperationState, Submission, Target, Tree, credential,
};
use serde_json::json;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

#[path = "owners/authority.rs"]
mod authority;
#[path = "owners/lifetime.rs"]
mod lifetime;
#[path = "owners/readiness.rs"]
mod readiness;
#[path = "owners/startup.rs"]
mod startup;

fn app(mode: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("build/fixtures")
        .join(mode)
        .join("Counter.app")
}
fn client(root: &Path) -> Client {
    Client::new(
        std::env::var_os("APPSIM_CLI").expect("supply a separately built engine"),
        credential(),
    )
    .with_root(root.join("private-state"))
}
fn wait(client: &Client, target: &Target, ready: bool) -> appsim::Status {
    if ready {
        return startup::wait(client, target, |s| s.health == "interactive", || {});
    }
    let until = Instant::now() + Duration::from_secs(12);
    loop {
        let run = client.status(target).unwrap();
        if run.stage == "exited" {
            return run;
        }
        assert!(Instant::now() < until, "{run:?}");
        thread::sleep(Duration::from_millis(50));
    }
}
struct Managed<'a>(&'a Client, Target);
impl Drop for Managed<'_> {
    fn drop(&mut self) {
        let client = self.0;
        let target = &self.1;
        let _ = client.stop(target);
        let end = Instant::now() + Duration::from_secs(12);
        while Instant::now() < end {
            if let Ok(run) = client.reconcile(target) {
                if run.storage == "disposed" {
                    return;
                }
                if run.cleanup == "complete"
                    && let Ok(disposer) = client.grant(target, "dispose")
                    && let Ok(ticket) = disposer.reserve()
                {
                    let _ = disposer.dispose(target, &ticket);
                }
            }
            thread::sleep(Duration::from_millis(40));
        }
        if !thread::panicking() {
            panic!("cleanup unconfirmed");
        }
    }
}
fn center(tree: &Tree, id: &str) -> (f64, f64) {
    let node = tree.nodes.iter().find(|n| n["id"] == id).unwrap();
    let rect = &node["frame"];
    let axis = |i: usize| rect[i].as_f64().unwrap() + rect[i + 2].as_f64().unwrap() / 2.0;
    (axis(0), axis(1))
}
fn counter(tree: &Tree) -> String {
    tree.nodes.iter().find(|n| n["id"] == "count").unwrap()["label"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn lost_receipts_recover_without_replaying_input() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("private-state");
    let binary = std::env::var_os("APPSIM_CLI").unwrap();
    let auth = credential();
    let sdk = Client::new(&binary, auth.clone()).with_root(&root);
    let app = app("swift-uikit");
    let build = sdk.inspect(&app).unwrap().build;
    let bridge = |mode: &str| {
        Command::new(&binary)
            .arg(mode)
            .env("APPSIM_RUST_ROOT", &root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap()
    };

    // Close only the response stream. The launch or tap may already
    // have reached the engine when the caller discovers the lost reply.
    let ticket = sdk.reserve().unwrap();
    let mut launch = bridge("request");
    drop(launch.stdout.take());
    let req = json!({"v":1,"id":"lost-launch","auth":auth,"cmd":"launch","ticket":ticket,
        "args":{"path":app,"name":"lost","build":build}});
    writeln!(launch.stdin.take().unwrap(), "{req}").unwrap();
    launch.wait().unwrap();
    let run = Managed(&sdk, sdk.operation(&ticket).unwrap().target().unwrap());
    wait(&sdk, &run.1, true);
    assert_eq!(
        sdk.manage(None, "list", "", json!({}))
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        1
    );
    let mut observer = sdk
        .grant(&run.1, "observer")
        .unwrap()
        .connect(&run.1)
        .unwrap();
    let tree = observer.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    let mut live = bridge("control");
    let mut input = live.stdin.take().unwrap();
    let mut output = BufReader::new(live.stdout.take().unwrap());
    let mut req = json!({"v":2,"id":"start","auth":auth,"cmd":"hello",
        "instance":run.1.instance,"generation":run.1.generation});
    writeln!(input, "{req}").unwrap();
    let mut line = String::new();
    output.read_line(&mut line).unwrap();
    let response: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(response["ok"]["build"], build);
    let ticket = sdk.reserve().unwrap();
    req["cmd"] = "touch".into();
    req["id"] = "lost-tap".into();
    req["ticket"] = ticket.clone().into();
    req["args"] = json!({"x":x,"y":y,"revision":tree.geometry.revision});
    drop(output);
    writeln!(input, "{req}").unwrap();
    drop(input);
    live.wait().unwrap();
    let successor = Client::new(binary, auth).with_root(root);
    assert_eq!(
        successor.operation(&ticket).unwrap().state,
        OperationState::Complete
    );
    let mut ui = successor.connect(&run.1).unwrap();
    assert!(matches!(
        ui.tap(&ticket, &tree.geometry, x, y).unwrap(),
        Submission::Prior(_)
    ));
    assert_eq!(counter(&observer.tree().unwrap()), "1");
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn cloning_twice_with_one_ticket_yields_one_published_destination() {
    let tmp = tempfile::tempdir().unwrap();
    let sdk = client(tmp.path());
    let app = app("normal");
    let build = sdk.inspect(&app).unwrap().build;
    let source = Managed(
        &sdk,
        sdk.launch(&app, &build, "source", &sdk.reserve().unwrap())
            .unwrap(),
    );
    wait(&sdk, &source.1, true);
    sdk.stop(&source.1).unwrap();
    wait(&sdk, &source.1, false);
    let ticket = sdk.reserve().unwrap();
    let copy = || {
        sdk.clone_instance(
            &source.1,
            "clone",
            CloneOptions {
                include_data: true,
                ..Default::default()
            },
            &ticket,
        )
    };
    let destination = Managed(&sdk, copy().unwrap());
    assert_eq!(copy().unwrap(), destination.1);
    assert_eq!(
        sdk.status(&destination.1).unwrap().reason.as_deref(),
        Some("cloned")
    );
    assert_eq!(
        sdk.manage(None, "list", "", json!({}))
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        2
    );
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn duplicate_launch_and_recovery() {
    let tmp = tempfile::tempdir().unwrap();
    let sdk = client(tmp.path());
    let app = app("swift-uikit");
    let input = sdk.inspect(&app).unwrap();
    let ticket = sdk.reserve().unwrap();
    let submit = || sdk.launch(&app, &input.build, "exclusive", &ticket);
    let replies = thread::scope(|s| {
        let a = s.spawn(submit);
        let b = s.spawn(submit);
        [a.join().unwrap(), b.join().unwrap()]
    });
    let run = Managed(&sdk, sdk.operation(&ticket).unwrap().target().unwrap());
    for result in replies {
        assert_eq!(result.unwrap(), run.1);
    }
    wait(&sdk, &run.1, true);
    assert_eq!(
        sdk.launch(&app, &input.build, "exclusive", &sdk.reserve().unwrap()),
        Err(ClientError("conflict".into()))
    );
    let mut original = sdk.connect(&run.1).unwrap();
    let first = original.tree().unwrap();
    let (x, y) = center(&first, "increment");
    let canceled = sdk.reserve().unwrap();
    assert_eq!(
        sdk.cancel(&canceled).unwrap().state,
        OperationState::Canceled
    );
    assert_eq!(
        original
            .tap(&canceled, &first.geometry, x, y)
            .unwrap_err()
            .0,
        "canceled"
    );
    assert_eq!(counter(&original.tree().unwrap()), "0");
    let ticket = sdk.reserve().unwrap();
    let _ = original.tap(&ticket, &first.geometry, x, y).unwrap();
    drop(original);
    let mut fresh = sdk.connect(&run.1).unwrap();
    let old_disposer = sdk.grant(&run.1, "dispose").unwrap();
    assert_eq!(
        sdk.operation(&ticket).unwrap().state,
        OperationState::Complete
    );
    assert!(matches!(
        fresh.tap(&ticket, &first.geometry, x, y).unwrap(),
        Submission::Prior(_)
    ));
    assert_eq!(counter(&fresh.tree().unwrap()), "1");
    let viewer = sdk.grant(&run.1, "observer").unwrap();
    assert_eq!(viewer.stop(&run.1).unwrap_err().0, "denied");
    assert_eq!(
        viewer
            .renew(&run.1, &viewer.reserve().unwrap())
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(
        counter(&viewer.connect(&run.1).unwrap().tree().unwrap()),
        "1"
    );
    assert_eq!(
        fresh.call("unrecognized", "", json!({})).unwrap_err().0,
        "unknown_command"
    );
    sdk.stop(&run.1).unwrap();
    wait(&sdk, &run.1, false);
    let next = sdk
        .relaunch(&run.1, &app, &input.build, &sdk.reserve().unwrap())
        .unwrap();
    let mut run = run;
    let old = std::mem::replace(&mut run.1, next);
    wait(&sdk, &run.1, true);
    assert_eq!(old.instance, run.1.instance);
    assert_ne!(old.generation, run.1.generation);
    assert_eq!(sdk.stop(&old).unwrap_err().0, "stale_generation");
    assert_eq!(
        fresh
            .tap(&sdk.reserve().unwrap(), &first.geometry, x, y)
            .unwrap_err()
            .0,
        "stale_generation"
    );
    assert_eq!(
        old_disposer
            .dispose(&old, &old_disposer.reserve().unwrap())
            .unwrap_err()
            .0,
        "stale_generation"
    );
    assert_eq!(
        old_disposer
            .dispose(&run.1, &old_disposer.reserve().unwrap())
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(viewer.status(&run.1).unwrap_err().0, "denied");
    assert_eq!(counter(&sdk.connect(&run.1).unwrap().tree().unwrap()), "0");
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn competing_owners_cannot_bind_the_same_name_or_cross_grants() {
    let tmp = tempfile::tempdir().unwrap();
    let clients = [client(tmp.path()), client(tmp.path())];
    let path = app("swift-uikit");
    let build = clients[0].inspect(&path).unwrap().build;
    let tickets = clients.each_ref().map(|c| c.reserve().unwrap());
    let submit = |index: usize| clients[index].launch(&path, &build, "race", &tickets[index]);
    let [left, right] = thread::scope(|group| {
        let a = group.spawn(|| submit(0));
        let b = group.spawn(|| submit(1));
        [a.join().unwrap(), b.join().unwrap()]
    });
    let (winner, loser, target) = match (left, right) {
        (Ok(target), Err(ClientError(e))) if e == "conflict" => (0, 1, target),
        (Err(ClientError(e)), Ok(target)) if e == "conflict" => (1, 0, target),
        other => panic!("expected one exclusive claim: {other:?}"),
    };
    let owner = &clients[winner];
    let other = &clients[loser];
    let run = Managed(owner, target);
    wait(owner, &run.1, true);
    let sibling = Managed(
        other,
        other
            .launch(&path, &build, "sibling", &other.reserve().unwrap())
            .unwrap(),
    );
    startup::wait(
        other,
        &sibling.1,
        |s| s.health == "interactive",
        || {
            owner.renew(&run.1, &owner.reserve().unwrap()).unwrap();
        },
    );
    let mut observer = other.connect(&sibling.1).unwrap();
    let before = observer.tree().unwrap();
    let (x, y) = center(&before, "increment");
    assert!(
        matches!(observer.tap(&other.reserve().unwrap(), &before.geometry, x, y),
        Ok(Submission::New(dispatch)) if dispatch.dispatched)
    );
    assert_eq!(other.status(&run.1).unwrap_err().0, "denied");
    assert_eq!(other.stop(&run.1).unwrap_err().0, "denied");
    assert_eq!(other.operation(&tickets[winner]).unwrap_err().0, "expired");
    assert_eq!(owner.stop(&sibling.1).unwrap_err().0, "denied");
    assert_eq!(
        counter(&owner.connect(&run.1).unwrap().tree().unwrap()),
        "0"
    );
    drop(run);
    assert_eq!(counter(&observer.tree().unwrap()), "1");
    assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn reject_changed_build_and_separate_startup_from_stability() {
    let tmp = tempfile::tempdir().unwrap();
    let sdk = client(tmp.path());
    let idle = app("swift-uikit");
    let hash = sdk.inspect(&idle).unwrap().build;
    assert_eq!(
        sdk.launch(&app("animated"), &hash, "changed", &sdk.reserve().unwrap())
            .unwrap_err()
            .0,
        "build_changed"
    );
    assert_eq!(sdk.manage(None, "list", "", json!({})).unwrap(), json!([]));
    let sibling = Managed(
        &sdk,
        sdk.launch(&idle, &hash, "idle", &sdk.reserve().unwrap())
            .unwrap(),
    );
    wait(&sdk, &sibling.1, true);
    let mut observer = sdk.connect(&sibling.1).unwrap();
    assert_eq!(
        observer
            .call("settle", "", json!({"quiet_ms":200}))
            .unwrap()["stable"],
        true
    );
    for (mode, health) in [
        ("stall-on-start", "stalled"),
        ("no-surface", "no_surface"),
        ("animated", "interactive"),
    ] {
        let path = app(mode);
        let build = sdk.inspect(&path).unwrap().build;
        let run = Managed(
            &sdk,
            sdk.launch(&path, &build, mode, &sdk.reserve().unwrap())
                .unwrap(),
        );
        startup::wait(
            &sdk,
            &run.1,
            |status| {
                if mode != "animated" {
                    assert!(status.interactive_ms.is_none());
                }
                status.health == health
            },
            || {
                sdk.renew(&sibling.1, &sdk.reserve().unwrap()).unwrap();
            },
        );
        if mode == "animated" {
            let mut moving = sdk.connect(&run.1).unwrap();
            let value = moving.call("settle", "", json!({"quiet_ms":250})).unwrap();
            assert_eq!(value["stable"], false);
            assert_eq!(value["reason"], "timeout");
            assert_eq!(sdk.status(&run.1).unwrap().health, "interactive");
        } else {
            assert_eq!(sdk.status(&run.1).unwrap().stage, "starting");
            assert!(matches!(sdk.connect(&run.1), Err(ClientError(code)) if code=="not_ready"));
        }
        drop(run);
        assert_eq!(counter(&observer.tree().unwrap()), "0");
        sdk.renew(&sibling.1, &sdk.reserve().unwrap()).unwrap();
    }
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn independent_reader_survives_renewal_and_duplicate_concurrent_taps() {
    let tmp = tempfile::tempdir().unwrap();
    let sdk = client(tmp.path());
    let app = app("swift-uikit");
    let build = sdk.inspect(&app).unwrap().build;
    let run = Managed(
        &sdk,
        sdk.launch(&app, &build, "renewal", &sdk.reserve().unwrap())
            .unwrap(),
    );
    let first = wait(&sdk, &run.1, true);
    let observer = sdk.grant(&run.1, "observer").unwrap();
    let mut viewer = observer.connect(&run.1).unwrap();
    let limit = Instant::now() + Duration::from_secs(42);
    loop {
        assert!(
            Instant::now() < limit,
            "owner did not outlive the first lease"
        );
        assert_eq!(counter(&viewer.tree().unwrap()), "0");
        if observer.status(&run.1).unwrap().progress_ms.unwrap() >= first.expires_ms {
            break;
        }
        assert!(matches!(sdk.renew(&run.1,&sdk.reserve().unwrap()).unwrap(),
            Submission::New(lease) if lease.expires_ms>first.expires_ms));
        thread::sleep(Duration::from_secs(8));
    }
    let tree = viewer.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    let ticket = sdk.reserve().unwrap();
    let target = &run.1;
    let submit = || {
        sdk.connect(target)
            .unwrap()
            .tap(&ticket, &tree.geometry, x, y)
            .unwrap()
    };
    let replies = thread::scope(|scope| {
        let a = scope.spawn(submit);
        let b = scope.spawn(submit);
        [a.join().unwrap(), b.join().unwrap()]
    });
    assert_eq!(
        replies
            .iter()
            .filter(|s| matches!(s,Submission::New(d) if d.dispatched))
            .count(),
        1
    );
    assert_eq!(
        sdk.operation(&ticket).unwrap().state,
        OperationState::Complete
    );
    assert_eq!(counter(&viewer.tree().unwrap()), "1");
    assert!(viewer.screenshot().unwrap().len() > 8);
    assert_eq!(sdk.inspect(&app).unwrap().build, build);
}

#[test]
#[ignore = "requires a packaged engine and owned test bundles"]
fn uncertain_input_and_exit_evidence() {
    let tmp = tempfile::tempdir().unwrap();
    let sdk = client(tmp.path());
    for mode in ["exit-on-start", "exit-on-tap", "ignore-stop"] {
        let input = app(mode);
        let build = sdk.inspect(&input).unwrap().build;
        let run = Managed(
            &sdk,
            sdk.launch(&input, &build, mode, &sdk.reserve().unwrap())
                .unwrap(),
        );
        if mode != "exit-on-start" {
            wait(&sdk, &run.1, true);
            let mut ui = sdk.connect(&run.1).unwrap();
            let tree = ui.tree().unwrap();
            let (x, y) = center(
                &tree,
                if mode == "ignore-stop" {
                    "stall"
                } else {
                    "increment"
                },
            );
            let ticket = sdk.reserve().unwrap();
            assert_eq!(
                ui.tap(&ticket, &tree.geometry, x, y).unwrap_err().0,
                "outcome_unknown"
            );
            assert_eq!(
                sdk.operation(&ticket).unwrap().state,
                OperationState::Unknown
            );
            if mode == "ignore-stop" {
                sdk.stop(&run.1).unwrap();
            }
        }
        let status = wait(&sdk, &run.1, false);
        let exit = status.exit.unwrap();
        match mode {
            "exit-on-start" => assert_eq!(exit["code"], 23),
            "exit-on-tap" => assert_eq!(exit["code"], 24),
            _ => assert_eq!(exit["forced"], true),
        }
    }
}

// Only the test coordinator uses the pause files. Both clients use the public
// SDK to observe effects and recover operations. No private records are read.
#[cfg(feature = "test-hooks")]
mod paused {
    use super::*;
    use std::fs;

    mod admission;
    mod allocation;
    mod disposal;
    mod expiry;
    mod late_receipt;
    mod missing_identity;
    mod preparation;
    mod publication;
    mod recovery;
    mod retired_owner;
    mod spawn_receipt;
    mod substitution;
    mod traffic_limits;

    struct Barrier(PathBuf, PathBuf);

    impl Barrier {
        fn new(root: &Path, point: &str) -> Self {
            let state = root.join("private-state");
            let gate = state.join(format!("wait-{point}"));
            let hit = state.join(format!("hit-{point}"));
            if hit.exists() {
                fs::remove_file(&hit).unwrap();
            }
            fs::File::create_new(&gate).unwrap();
            Self(gate, hit)
        }

        fn reached(&self) {
            let until = Instant::now() + Duration::from_secs(6);
            while !self.1.is_file() {
                assert!(Instant::now() < until, "debug pause not reached");
                thread::sleep(Duration::from_millis(5));
            }
        }
    }

    impl Drop for Barrier {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }

    fn start<'a>(sdk: &'a Client, name: &str) -> Managed<'a> {
        let path = app("swift-uikit");
        let build = sdk.inspect(&path).unwrap().build;
        let target = sdk
            .launch(&path, &build, name, &sdk.reserve().unwrap())
            .unwrap();
        Managed(sdk, target)
    }

    #[test]
    #[ignore = "requires the debug engine with test-hooks"]
    fn writer_contention_after_dispatch_never_replays() {
        let root = tempfile::tempdir().unwrap();
        let owner = client(root.path());
        let other = client(root.path());
        let sibling = start(&other, "sibling");
        wait(&other, &sibling.1, true);
        let mut independent = other.connect(&sibling.1).unwrap();
        let run = start(&owner, "contended");
        wait(&owner, &run.1, true);
        let mut driver = owner.connect(&run.1).unwrap();
        let tree = driver.tree().unwrap();
        let (x, y) = center(&tree, "increment");
        assert_eq!(counter(&tree), "0");

        for (held, expected, count) in [
            (false, OperationState::Complete, "1"),
            (true, OperationState::Dispatching, "2"),
        ] {
            let ticket = owner.reserve().unwrap();
            let renewal = other.reserve().unwrap();
            let outcome = thread::scope(|scope| {
                let after_ui = Barrier::new(root.path(), "after-ui");
                let tap = scope.spawn(|| driver.tap(&ticket, &tree.geometry, x, y));
                after_ui.reached();

                // A second owner holds the registry's actual write transaction.
                // Only release the tap for receipt persistence once the renewal
                // has acquired that transaction.
                let writer = Barrier::new(root.path(), "before-commit");
                let renew = scope.spawn(|| other.renew(&sibling.1, &renewal));
                writer.reached();
                assert_eq!(counter(&independent.tree().unwrap()), "0");
                drop(after_ui);
                if held {
                    let until = Instant::now() + Duration::from_secs(2);
                    while !tap.is_finished() {
                        assert!(Instant::now() < until, "receipt write did not time out");
                        thread::sleep(Duration::from_millis(5));
                    }
                } else {
                    thread::sleep(Duration::from_millis(80));
                    assert!(!tap.is_finished(), "receipt returned before writer release");
                }
                drop(writer);
                assert!(matches!(renew.join().unwrap(), Ok(Submission::New(_))));
                tap.join().unwrap()
            });

            if held {
                assert_eq!(outcome.unwrap_err().0, "outcome_unknown");
                // Reservation maintenance must leave this uncertain intent alone.
                let maintenance = owner.reserve().unwrap();
                owner.cancel(&maintenance).unwrap();
            } else {
                assert!(matches!(outcome, Ok(Submission::New(d)) if d.dispatched));
            }
            let evidence = owner.operation(&ticket).unwrap();
            assert_eq!(evidence.state, expected);
            assert_eq!(evidence.target().as_ref(), Some(&run.1));
            let mut fresh = owner.connect(&run.1).unwrap();
            assert!(matches!(
                fresh.tap(&ticket, &tree.geometry, x, y),
                Ok(Submission::Prior(prior)) if prior.state == expected
            ));
            assert_eq!(counter(&fresh.tree().unwrap()), count);
            if held {
                drop(fresh);
                owner.stop(&run.1).unwrap();
                assert_eq!(wait(&owner, &run.1, false).cleanup, "complete");
                assert_eq!(
                    owner.operation(&ticket).unwrap().state,
                    OperationState::Unknown
                );
            }
        }
        assert_eq!(counter(&independent.tree().unwrap()), "0");
    }

    #[test]
    #[ignore = "requires the debug engine with test-hooks"]
    fn expired_queued_input_never_runs_after_a_lost_receipt() {
        let root = tempfile::tempdir().unwrap();
        let owner = client(root.path());
        let other = client(root.path());
        let sibling = start(&other, "sibling");
        wait(&other, &sibling.1, true);
        let mut independent = other.connect(&sibling.1).unwrap();
        let run = start(&owner, "queued");
        wait(&owner, &run.1, true);
        let mut driver = owner.connect(&run.1).unwrap();
        let tree = driver.tree().unwrap();
        let (x, y) = center(&tree, "increment");
        let ticket = owner.reserve().unwrap();
        thread::scope(|scope| {
            let gate = Barrier::new(root.path(), "queued");
            let tap = scope.spawn(|| driver.tap(&ticket, &tree.geometry, x, y));
            gate.reached();
            assert_eq!(counter(&independent.tree().unwrap()), "0");
            // Keep the queue paused through the SDK's full deadline. The
            // missing receipt alone cannot establish whether input ran.
            assert_eq!(tap.join().unwrap().unwrap_err().0, "outcome_unknown");
            assert_eq!(
                owner.operation(&ticket).unwrap().state,
                OperationState::Queued
            );
            drop(gate);
        });
        let until = Instant::now() + Duration::from_secs(4);
        loop {
            let op = owner.operation(&ticket).unwrap();
            if op.state == OperationState::Rejected {
                assert_eq!(op.result.unwrap()["error"], "deadline");
                break;
            }
            assert_eq!(op.state, OperationState::Queued);
            assert!(Instant::now() < until, "expired ticket still queued");
            thread::sleep(Duration::from_millis(20));
        }
        let mut fresh = owner.connect(&run.1).unwrap();
        assert!(matches!(
            fresh.tap(&ticket, &tree.geometry, x, y),
            Ok(Submission::Prior(prior)) if prior.state == OperationState::Rejected
        ));
        assert_eq!(counter(&fresh.tree().unwrap()), "0");
        assert_eq!(counter(&independent.tree().unwrap()), "0");
    }

    #[test]
    #[ignore = "requires the debug engine with test-hooks"]
    fn cancellation_before_and_after_dispatch() {
        let root = tempfile::tempdir().unwrap();
        let owner = client(root.path());
        let other = client(root.path());
        let sibling = start(&other, "sibling");
        wait(&other, &sibling.1, true);
        let mut independent = other.connect(&sibling.1).unwrap();
        for point in ["queued", "dispatching", "after-ui"] {
            let run = start(&owner, point);
            wait(&owner, &run.1, true);
            let mut driver = owner.connect(&run.1).unwrap();
            let tree = driver.tree().unwrap();
            assert_eq!(counter(&tree), "0");
            let (x, y) = center(&tree, "increment");
            let ticket = owner.reserve().unwrap();
            let outcome = thread::scope(|scope| {
                let gate = Barrier::new(root.path(), point);
                let submission = scope.spawn(|| driver.tap(&ticket, &tree.geometry, x, y));
                gate.reached();
                let state = owner.cancel(&ticket).unwrap().state;
                assert_eq!(
                    state,
                    if point == "queued" {
                        OperationState::Canceled
                    } else {
                        OperationState::Dispatching
                    }
                );
                assert_eq!(counter(&independent.tree().unwrap()), "0");
                drop(gate);
                submission.join().unwrap()
            });
            let mut fresh = owner.connect(&run.1).unwrap();
            let evidence = owner.operation(&ticket).unwrap();
            if point == "queued" {
                assert_eq!(outcome.unwrap_err().0, "canceled");
                assert_eq!(evidence.state, OperationState::Canceled);
                assert_eq!(counter(&fresh.tree().unwrap()), "0");
            } else {
                assert!(matches!(outcome,Ok(Submission::New(r)) if r.dispatched));
                assert_eq!(evidence.state, OperationState::Complete);
                assert!(matches!(
                    fresh.tap(&ticket, &tree.geometry, x, y),
                    Ok(Submission::Prior(_))
                ));
                assert_eq!(counter(&fresh.tree().unwrap()), "1");
            }
            other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        }
        assert_eq!(counter(&independent.tree().unwrap()), "0");
    }

    #[test]
    #[ignore = "requires the debug engine with test-hooks"]
    fn stopping_before_release_prevents_interaction() {
        let root = tempfile::tempdir().unwrap();
        let owner = client(root.path());
        let sibling = start(&owner, "sibling");
        wait(&owner, &sibling.1, true);
        let mut independent = owner.connect(&sibling.1).unwrap();
        let gate = Barrier::new(root.path(), "pre-release");
        let run = start(&owner, "stopped");
        gate.reached();
        let status = owner.status(&run.1).unwrap();
        assert_eq!(status.stage, "starting");
        assert!(status.spawned_ms.is_some());
        assert_eq!(owner.stop(&run.1).unwrap()["accepted"], true);
        drop(gate);
        let exited = wait(&owner, &run.1, false);
        assert_eq!(exited.reason.as_deref(), Some("requested"));
        assert!(exited.interactive_ms.is_none());
        assert_eq!(exited.cleanup, "complete");
        assert_eq!(counter(&independent.tree().unwrap()), "0");
    }
}
