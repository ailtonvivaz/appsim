//! The observer holds the registry transaction and checks the original processes.
//! Only the two SDK clients and their grants make requests to the engine.

use super::*;
use std::process::{Child, ChildStdout};

struct Schedule {
    child: Child,
    events: BufReader<ChildStdout>,
}

impl Schedule {
    fn new(root: &Path, subject: &Target, sibling: &Target) -> Self {
        let mut child = Command::new("python3")
            .args(["-I", "-B"])
            .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/owners/authority_observer.py"))
            .arg(root.join("private-state"))
            .args([
                &subject.instance,
                &subject.generation,
                &sibling.instance,
                &sibling.generation,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let events = BufReader::new(child.stdout.take().unwrap());
        Self { child, events }
    }

    fn at(&mut self, phase: &str, check: impl FnOnce()) {
        let mut event = String::new();
        self.events.read_line(&mut event).unwrap();
        assert_eq!(event.trim_end(), phase);
        check();
        writeln!(self.child.stdin.as_mut().unwrap(), "next").unwrap();
    }
}

impl Drop for Schedule {
    fn drop(&mut self) {
        // EOF also releases a held transaction on an assertion failure.
        drop(self.child.stdin.take());
        let result = self.child.wait();
        if !thread::panicking() {
            assert!(result.unwrap().success(), "authority observer failed");
        }
    }
}

fn recover(owner: &Client, target: &Target) {
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        match owner.reconcile(target) {
            Ok(status) if status.stage == "exited" => {
                assert_eq!(status.cleanup, "complete");
                assert_eq!(status.storage, "retained");
                assert!(status.confirmed_ms.is_some());
                return;
            }
            Ok(_) => {}
            Err(error) if error.0 == "busy" => {}
            Err(error) => panic!("unexpected recovery failure: {error}"),
        }
        assert!(Instant::now() < until, "stop did not converge");
        thread::sleep(Duration::from_millis(40));
    }
}

#[test]
#[ignore = "requires APPSIM_CLI, owned fixtures and a Python test observer"]
fn only_the_owner_can_stop_with_an_exclusive_registry_writer() {
    let root = tempfile::tempdir().unwrap();
    let owner = client(root.path());
    let other = client(root.path());
    let path = app("swift-uikit");
    let build = owner.inspect(&path).unwrap().build;
    let launch = |sdk: &Client, name: &str| {
        let offline = appsim::LaunchOptions {
            offline: Some(true),
            ..Default::default()
        };
        sdk.launch_with_options(&path, &build, name, &sdk.reserve().unwrap(), offline)
            .unwrap()
    };
    let sibling = Managed(&other, launch(&other, "sibling"));
    wait(&other, &sibling.1, true);
    let run = Managed(&owner, launch(&owner, "subject"));
    startup::wait(
        &owner,
        &run.1,
        |s| s.health == "interactive",
        || {
            other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        },
    );

    let mut independent = other.connect(&sibling.1).unwrap();
    let tree = independent.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    independent
        .tap(&other.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&independent.tree().unwrap()), "1");
    let observer = owner.grant(&run.1, "observer").unwrap();
    let mut reader = observer.connect(&run.1).unwrap();
    assert_eq!(reader.hello["can_drive"], false);
    let tree = reader.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    let ticket = observer.reserve().unwrap();
    assert_eq!(
        reader.tap(&ticket, &tree.geometry, x, y).unwrap_err().0,
        "denied"
    );
    observer.cancel(&ticket).unwrap();
    assert_eq!(observer.stop(&run.1).unwrap_err().0, "denied");
    assert_eq!(counter(&reader.tree().unwrap()), "0");
    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();

    let mut schedule = Schedule::new(root.path(), &run.1, &sibling.1);
    schedule.at("live-offline", || {
        assert_eq!(reader.tree().unwrap_err().0, "disconnected");
        assert!(matches!(reader.screenshot(), Err(ClientError(e)) if e == "disconnected"));
        assert!(matches!(owner.connect(&run.1), Err(ClientError(e)) if e == "disconnected"));
        assert_eq!(counter(&independent.tree().unwrap()), "1");
    });
    schedule.at("live-restored", || {
        assert_eq!(counter(&reader.tree().unwrap()), "0");
        assert_eq!(owner.status(&run.1).unwrap().health, "interactive");
    });
    drop(reader);
    drop(independent);
    schedule.at("manage-offline", || {
        assert_eq!(owner.status(&run.1).unwrap_err().0, "busy");
        assert_eq!(owner.stop(&run.1).unwrap_err().0, "disconnected");
    });
    schedule.at("exclusive-reader", || {
        assert_eq!(observer.stop(&run.1).unwrap_err().0, "denied");
        assert_eq!(other.stop(&run.1).unwrap_err().0, "denied");
    });
    schedule.at("exclusive-owner", || {
        let requested = Instant::now();
        let reply = owner.stop(&run.1).unwrap();
        assert!(requested.elapsed() < Duration::from_secs(2));
        assert_eq!(reply["accepted"], true);
        assert_eq!(reply["cleanup"], "pending");
    });
    // The observer confirms child exit before it releases the writer.
    schedule.at("unlocked", || {
        recover(&owner, &run.1);
        assert_eq!(observer.status(&run.1).unwrap().stage, "exited");
        assert!(matches!(observer.connect(&run.1), Err(ClientError(e)) if e == "not_ready"));
        // Even the owner needs a separate disposal grant after confirmed exit.
        for caller in [&observer, &owner] {
            let ticket = caller.reserve().unwrap();
            assert_eq!(caller.dispose(&run.1, &ticket).unwrap_err().0, "denied");
            assert_eq!(
                caller.cancel(&ticket).unwrap().state,
                OperationState::Canceled
            );
        }
        assert_eq!(owner.status(&run.1).unwrap().storage, "retained");
    });
    drop(run);
    schedule.at("subject-gone", || {
        assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
        assert_eq!(
            counter(&other.connect(&sibling.1).unwrap().tree().unwrap()),
            "1"
        );
        assert_eq!(other.stop(&sibling.1).unwrap()["accepted"], true);
        assert_eq!(wait(&other, &sibling.1, false).cleanup, "complete");
    });
    drop(sibling);
    schedule.at("finished", || {});
}
