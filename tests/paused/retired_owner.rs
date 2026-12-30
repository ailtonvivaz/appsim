//! A supervisor can remain alive after closing a generation and releasing
//! the owner lock. The SDK never sees its PID or the test registry.
use super::*;
use std::process::Child;

struct Suspension(Child);

impl Suspension {
    fn start(root: &Path, run: &Target, sibling: &Target) -> Self {
        let ready = Barrier::new(root, "retired-observer");
        let child = Command::new("python3")
            .args(["-I", "-B"])
            .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/retired_observer.py"))
            .arg(root.join("private-state"))
            .args([
                &run.instance,
                &run.generation,
                &sibling.instance,
                &sibling.generation,
            ])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let observer = Self(child);
        ready.reached();
        observer
    }

    fn resume(mut self, successor: &Target) {
        writeln!(self.0.stdin.as_mut().unwrap(), "{}", successor.generation).unwrap();
        // Drop closes the pipe and waits for independent exit confirmation.
    }
}

impl Drop for Suspension {
    fn drop(&mut self) {
        // EOF releases the observer's suspension if the coordinator unwinds.
        drop(self.0.stdin.take());
        let deadline = Instant::now() + Duration::from_secs(7);
        let success = loop {
            match self.0.try_wait() {
                Ok(Some(status)) => break status.success(),
                Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(10)),
                _ => break false,
            }
        };
        if !thread::panicking() {
            assert!(success, "exit observation failed");
        }
    }
}

fn check_data(ui: &mut appsim::Control, live: u32, saved: u32) {
    let tree = ui.tree().unwrap();
    assert_eq!(counter(&tree), live.to_string());
    let stored = tree
        .nodes
        .iter()
        .find(|node| node["id"] == "stored")
        .unwrap();
    assert_eq!(stored["label"], format!("preferences {saved} key {saved}"));
}

fn save(owner: &Client, ui: &mut appsim::Control, value: u32) -> String {
    let mut tap = |key: &str| {
        let tree = ui.tree().unwrap();
        let (x, y) = center(&tree, key);
        let ticket = owner.reserve().unwrap();
        assert!(matches!(
            ui.tap(&ticket, &tree.geometry, x, y),
            Ok(Submission::New(dispatch)) if dispatch.dispatched
        ));
        ticket
    };
    for _ in 0..value {
        tap("increment");
    }
    let ticket = tap("save");
    check_data(ui, value, value);
    ticket
}

fn authority(run: &Managed<'_>) -> (Target, u64, u64, u64) {
    let state = run.0.reconcile(&run.1).unwrap();
    assert!(state.held);
    assert_eq!(state.stage, "running");
    assert_eq!(state.health, "interactive");
    (
        state.target,
        state.spawned_ms.unwrap(),
        state.interactive_ms.unwrap(),
        state.expires_ms,
    )
}

fn relaunch(run: &mut Managed<'_>, owner: &Client, path: &Path, build: &str) -> Target {
    let next = owner
        .relaunch(&run.1, path, build, &owner.reserve().unwrap())
        .unwrap();
    let old = std::mem::replace(&mut run.1, next);
    assert_eq!(old.instance, run.1.instance);
    assert_ne!(old.generation, run.1.generation);
    assert_eq!(wait(owner, &run.1, true).offline, Some(true));
    old
}

fn verify_persistence(run: &mut Managed<'_>, path: &Path, build: &str, saved: u32) {
    let owner = run.0;
    owner.stop(&run.1).unwrap();
    assert_eq!(wait(owner, &run.1, false).cleanup, "complete");
    let deadline = Instant::now() + Duration::from_secs(5);
    while owner.reconcile(&run.1).unwrap().held {
        assert!(Instant::now() < deadline, "owner lock still held");
        thread::sleep(Duration::from_millis(20));
    }
    relaunch(run, owner, path, build);
    check_data(&mut owner.connect(&run.1).unwrap(), 0, saved);
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn resumed_retired_supervisor_cannot_change_successor_or_sibling() {
    let root = tempfile::tempdir().unwrap();
    let secret = credential();
    let fresh = || {
        Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone())
            .with_root(root.path().join("private-state"))
    };
    let owner = fresh();
    let other = client(root.path());
    let path = app("normal");
    let build = owner.inspect(&path).unwrap().build;
    let launch = |sdk: &Client, name: &str| {
        let options = appsim::LaunchOptions {
            offline: Some(true),
            ..Default::default()
        };
        sdk.launch_with_options(&path, &build, name, &sdk.reserve().unwrap(), options)
            .unwrap()
    };
    let mut sibling = Managed(&other, launch(&other, "sibling"));
    assert_eq!(wait(&other, &sibling.1, true).offline, Some(true));
    let mut independent = other.connect(&sibling.1).unwrap();
    save(&other, &mut independent, 2);
    let mut run = Managed(&owner, launch(&owner, "subject"));
    assert_eq!(wait(&owner, &run.1, true).offline, Some(true));
    let saved = save(&owner, &mut owner.connect(&run.1).unwrap(), 1);
    let grant = owner.grant(&run.1, "driver").unwrap();
    let mut stale = grant.connect(&run.1).unwrap();
    let before = stale.tree().unwrap();
    let (x, y) = center(&before, "increment");
    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();

    let gate = Barrier::new(root.path(), "retired-owner");
    assert_eq!(owner.stop(&run.1).unwrap()["accepted"], true);
    gate.reached();
    let paused = Suspension::start(root.path(), &run.1, &sibling.1);
    drop(gate);

    // The old process is alive, suspended by the observer alone.
    let recovery = fresh();
    let retired = recovery
        .manage(Some(&run.1), "reconcile", "", json!({}))
        .unwrap();
    assert_ne!(retired["held"], true);
    assert_eq!(retired["stage"], "exited");
    assert_eq!(retired["cleanup"], "complete");
    assert_eq!(retired["storage"], "retained");
    assert!(retired["confirmed_ms"].is_u64());
    let old = relaunch(&mut run, &recovery, &path, &build);
    let previous = || {
        recovery
            .manage(Some(&old), "previous", "", json!({}))
            .unwrap()
    };
    assert_eq!(previous(), retired);
    let mut current = recovery.connect(&run.1).unwrap();
    check_data(&mut current, 0, 1);
    save(&recovery, &mut current, 3);
    check_data(&mut independent, 2, 2);
    recovery
        .renew(&run.1, &recovery.reserve().unwrap())
        .unwrap();
    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
    let active = (authority(&run), authority(&sibling));
    paused.resume(&run.1);

    assert_eq!(recovery.stop(&old).unwrap_err().0, "stale_generation");
    assert_eq!(recovery.reconcile(&old).unwrap_err().0, "stale_generation");
    let ticket = grant.reserve().unwrap();
    assert_eq!(
        stale.tap(&ticket, &before.geometry, x, y).unwrap_err().0,
        "stale_generation"
    );
    assert_eq!(
        grant.cancel(&ticket).unwrap().state,
        OperationState::Canceled
    );
    assert_eq!(grant.status(&run.1).unwrap_err().0, "denied");
    assert_eq!(previous(), retired);
    let receipt = recovery.operation(&saved).unwrap();
    assert_eq!(receipt.state, OperationState::Complete);
    assert_eq!(receipt.target().as_ref(), Some(&old));
    assert_eq!((authority(&run), authority(&sibling)), active);
    check_data(&mut current, 3, 3);
    check_data(&mut independent, 2, 2);
    drop((current, independent, stale));

    // Read persisted preferences and keychain values in fresh processes.
    verify_persistence(&mut run, &path, &build, 3);
    verify_persistence(&mut sibling, &path, &build, 2);
}
