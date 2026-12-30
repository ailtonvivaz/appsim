//! A fresh SDK client must distinguish a recorded wait result from a
//! confirmed exit. The independent observer controls one debug lookup.
use super::*;
use std::process::Child;

struct Observation(Child);

impl Drop for Observation {
    fn drop(&mut self) {
        // Closing the pipe unwinds the observer's fault before Managed drops.
        drop(self.0.stdin.take());
        let result = self.0.wait();
        if !thread::panicking() {
            assert!(result.unwrap().success(), "identity observer failed");
        }
    }
}

fn check_data(ui: &mut appsim::Control, count: u32, saved: u32) {
    let tree = ui.tree().unwrap();
    assert_eq!(counter(&tree), count.to_string());
    let label = tree
        .nodes
        .iter()
        .find(|node| node["id"] == "stored")
        .unwrap();
    assert_eq!(label["label"], format!("preferences {saved} key {saved}"));
}

fn save(client: &Client, ui: &mut appsim::Control, value: u32) -> String {
    let mut tap = |id: &str| {
        let tree = ui.tree().unwrap();
        let (x, y) = center(&tree, id);
        let ticket = client.reserve().unwrap();
        assert!(matches!(
            ui.tap(&ticket, &tree.geometry, x, y),
            Ok(Submission::New(result)) if result.dispatched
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

fn busy<T>(client: &Client, attempt: impl FnOnce(&str) -> appsim::Result<T>) {
    let ticket = client.reserve().unwrap();
    assert!(matches!(attempt(&ticket), Err(ClientError(e)) if e == "busy"));
    let receipt = client.operation(&ticket).unwrap();
    assert_eq!(receipt.state, OperationState::Reserved);
    assert!(receipt.target().is_none() && receipt.result.is_none());
    assert_eq!(
        client.cancel(&ticket).unwrap().state,
        OperationState::Canceled
    );
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn unconfirmed_child_blocks_retirement_until_identity_returns() {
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
    let sibling = Managed(&other, launch(&other, "sibling"));
    assert_eq!(wait(&other, &sibling.1, true).offline, Some(true));
    let mut independent = other.connect(&sibling.1).unwrap();
    save(&other, &mut independent, 2);
    let mut run = Managed(&owner, launch(&owner, "subject"));
    assert_eq!(wait(&owner, &run.1, true).offline, Some(true));
    let saved = save(&owner, &mut owner.connect(&run.1).unwrap(), 1);
    let disposer = owner.grant(&run.1, "dispose").unwrap();
    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();

    let mut observer = Observation(
        Command::new("python3")
            .args(["-I", "-B"])
            .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/identity_observer.py"))
            .arg(root.path().join("private-state"))
            .args([
                &run.1.instance,
                &run.1.generation,
                &sibling.1.instance,
                &sibling.1.generation,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut events = BufReader::new(observer.0.stdout.take().unwrap()).lines();
    let mut phase = |expected: &str| assert_eq!(events.next().unwrap().unwrap(), expected);
    let mut next = || writeln!(observer.0.stdin.as_mut().unwrap(), "next").unwrap();
    phase("stop");
    assert_eq!(owner.stop(&run.1).unwrap()["accepted"], true);
    next();

    // All three processes are gone, but the engine cannot prove that its
    // child identity is gone. A second owner request cannot override this.
    phase("blocked");
    let successor = fresh();
    let blocked = successor.status(&run.1).unwrap();
    assert_eq!(blocked.stage, "stopping");
    assert_eq!(blocked.cleanup, "blocked");
    assert_eq!(blocked.storage, "retained");
    assert_eq!(blocked.reason.as_deref(), Some("requested"));
    assert!(blocked.reconcile_required && blocked.confirmed_ms.is_none());
    assert!(blocked.exit.is_some() && blocked.stopping_ms.is_some());
    assert_eq!(
        successor.reconcile(&run.1).unwrap_err().0,
        "cleanup_blocked"
    );
    assert_eq!(successor.stop(&run.1).unwrap_err().0, "cleanup_blocked");
    assert!(matches!(successor.connect(&run.1), Err(ClientError(e)) if e == "not_ready"));
    busy(&successor, |ticket| {
        successor.relaunch(&run.1, &path, &build, ticket)
    });
    busy(&successor, |ticket| {
        let options = CloneOptions {
            include_data: true,
            ..Default::default()
        };
        successor.clone_instance(&run.1, "copy", options, ticket)
    });
    busy(&disposer, |ticket| disposer.dispose(&run.1, ticket));
    assert_eq!(owner.status(&run.1).unwrap().cleanup, "blocked");
    let receipt = successor.operation(&saved).unwrap();
    assert_eq!(receipt.state, OperationState::Complete);
    assert_eq!(receipt.target().as_ref(), Some(&run.1));
    check_data(&mut independent, 2, 2);
    next();

    phase("recover");
    let recovery = fresh();
    let confirmed = recovery.reconcile(&run.1).unwrap();
    assert_eq!(confirmed.stage, "exited");
    assert_eq!(confirmed.cleanup, "complete");
    assert_eq!(confirmed.storage, "retained");
    assert_eq!(confirmed.exit, blocked.exit);
    assert_eq!(confirmed.stopping_ms, blocked.stopping_ms);
    assert_eq!(confirmed.reason, blocked.reason);
    assert!(confirmed.confirmed_ms.unwrap() >= blocked.stopping_ms.unwrap());
    assert_eq!(
        owner.reconcile(&run.1).unwrap().confirmed_ms,
        confirmed.confirmed_ms
    );
    check_data(&mut independent, 2, 2);
    next();
    drop(observer);

    let original = run.1.clone();
    run.1 = recovery
        .relaunch(&original, &path, &build, &recovery.reserve().unwrap())
        .unwrap();
    assert_eq!(run.1.instance, original.instance);
    assert_ne!(run.1.generation, original.generation);
    assert_eq!(wait(&recovery, &run.1, true).offline, Some(true));
    check_data(&mut recovery.connect(&run.1).unwrap(), 0, 1);
    check_data(&mut independent, 2, 2);
    drop(run);
    check_data(&mut independent, 2, 2);
    drop(independent);
    drop(sibling);
}
