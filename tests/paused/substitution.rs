//! Only the external observer changes fixture paths. SDK clients use the same
//! public interfaces before, during and after a substitution.
use super::*;
use std::process::{Child, ChildStdout};

struct Observer {
    child: Child,
    events: BufReader<ChildStdout>,
}

impl Observer {
    fn new(root: &Path, subject: &Target, sibling: &Target) -> Self {
        let mut child = Command::new("python3")
            .args(["-I", "-B"])
            .arg(
                Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/substitution_observer.py"),
            )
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

    fn during(&mut self, phase: &str, check: impl FnOnce()) {
        let mut event = String::new();
        self.events.read_line(&mut event).unwrap();
        assert_eq!(event.trim_end(), phase);
        check();
        writeln!(self.child.stdin.as_mut().unwrap(), "next").unwrap();
    }
}

impl Drop for Observer {
    fn drop(&mut self) {
        // EOF restores displaced entries before Managed attempts cleanup,
        // including when a failed assertion interrupts a substitution.
        drop(self.child.stdin.take());
        let result = self.child.wait();
        if !thread::panicking() {
            assert!(result.unwrap().success(), "substitution observer failed");
        }
    }
}

fn unused(client: &Client, ticket: &str) {
    let receipt = client.operation(ticket).unwrap();
    assert_eq!(receipt.state, OperationState::Reserved);
    assert!(receipt.target().is_none() && receipt.result.is_none());
    assert_eq!(
        client.cancel(ticket).unwrap().state,
        OperationState::Canceled
    );
}

#[test]
#[ignore = "requires offline counter fixtures and a Python test observer"]
fn substituted_endpoints_and_directories_preserve_the_peer_and_retained_data() {
    let root = tempfile::tempdir().unwrap();
    let secret = credential();
    let fresh = || {
        Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone())
            .with_root(root.path().join("private-state"))
    };
    let owner = fresh();
    let other = client(root.path());
    let path = app("swift-uikit");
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
    let initial = wait(&other, &sibling.1, true);
    let run = Managed(&owner, launch(&owner, "subject"));
    assert_eq!(wait(&owner, &run.1, true).offline, Some(true));
    let mut independent = other.connect(&sibling.1).unwrap();
    let tree = independent.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    independent
        .tap(&other.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    let mut check_sibling = || {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let live = other.status(&sibling.1).unwrap();
        assert_eq!(live.health, "interactive");
        assert_eq!(live.interactive_ms, initial.interactive_ms);
        assert_eq!(counter(&independent.tree().unwrap()), "1");
    };
    check_sibling();
    let mut reader = owner.connect(&run.1).unwrap();
    let tree = reader.tree().unwrap();
    assert_eq!(counter(&tree), "0");
    let (x, y) = center(&tree, "increment");
    let refuse_path = |ui: &mut appsim::Control| {
        // The observer owns this link to a synthetic file outside the app.
        // A client may only request an in-memory capture.
        let output = root.path().join("private-state/capture-destination");
        assert!(matches!(
            ui.call("shot", "", json!({"path":output})),
            Err(ClientError(e)) if e == "invalid_request"
        ));
    };
    let mut observer = Observer::new(root.path(), &run.1, &sibling.1);
    observer.during("live", || {
        // The invalid path is rejected before connecting. Each valid call
        // must reach the substitute and close before writing the first byte.
        refuse_path(&mut reader);
        assert_eq!(reader.tree().unwrap_err().0, "denied");
        assert!(matches!(reader.screenshot(), Err(ClientError(e)) if e == "denied"));
        let ticket = owner.reserve().unwrap();
        assert_eq!(
            reader.tap(&ticket, &tree.geometry, x, y).unwrap_err().0,
            "denied"
        );
        unused(&fresh(), &ticket);
        assert!(matches!(fresh().connect(&run.1), Err(ClientError(e)) if e == "denied"));
        check_sibling();
    });
    observer.during("live-restored", || {
        assert_eq!(counter(&reader.tree().unwrap()), "0");
        let mut restored = fresh().connect(&run.1).unwrap();
        assert_eq!(counter(&restored.tree().unwrap()), "0");
        refuse_path(&mut restored);
        let png = restored.screenshot().unwrap();
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
        const MARKER: &[u8] = b"synthetic-substitution-sentinel";
        assert!(!png.windows(MARKER.len()).any(|window| window == MARKER));
    });
    observer.during("manage", || {
        let ticket = owner.reserve().unwrap();
        assert_eq!(owner.renew(&run.1, &ticket).unwrap_err().0, "denied");
        unused(&fresh(), &ticket);
        assert_eq!(fresh().stop(&run.1).unwrap_err().0, "denied");
        assert_eq!(counter(&reader.tree().unwrap()), "0");
        check_sibling();
    });
    drop(reader);
    observer.during("manage-restored", || {
        let successor = fresh();
        assert_eq!(successor.stop(&run.1).unwrap()["accepted"], true);
        let stopped = wait(&successor, &run.1, false);
        assert_eq!(stopped.cleanup, "complete");
        assert_eq!(stopped.storage, "retained");
    });

    let disposer = owner.grant(&run.1, "dispose").unwrap();
    observer.during("terminal", || {
        // Once the run exits, a listener at its old path cannot be adopted
        // or removed. Rejection precedes admission of the disposal ticket.
        assert_eq!(fresh().reconcile(&run.1).unwrap_err().0, "unsafe_storage");
        let ticket = disposer.reserve().unwrap();
        assert_eq!(
            disposer.dispose(&run.1, &ticket).unwrap_err().0,
            "unsafe_storage"
        );
        unused(&disposer, &ticket);
        check_sibling();
    });
    for name in ["home", "state", "instance"] {
        let ticket = disposer.reserve().unwrap();
        observer.during(name, || {
            assert_eq!(
                disposer.dispose(&run.1, &ticket).unwrap_err().0,
                "unsafe_storage"
            );
            let receipt = fresh()
                .grant(&run.1, "dispose")
                .unwrap()
                .operation(&ticket)
                .unwrap();
            assert_eq!(receipt.state, OperationState::Rejected);
            assert_eq!(receipt.target().as_ref(), Some(&run.1));
            assert_eq!(receipt.result, Some(json!({"error":"unsafe_storage"})));
            assert_eq!(fresh().status(&run.1).unwrap().storage, "retained");
            check_sibling();
        });
        observer.during(&format!("{name}-restored"), || {
            let retry = fresh().grant(&run.1, "dispose").unwrap();
            assert!(matches!(
                retry.dispose(&run.1, &ticket),
                Ok(Submission::Prior(op)) if op.state == OperationState::Rejected
            ));
            assert_eq!(fresh().reconcile(&run.1).unwrap().storage, "retained");
        });
    }
    observer.during("dispose", || {
        let successor = fresh().grant(&run.1, "dispose").unwrap();
        let ticket = successor.reserve().unwrap();
        assert!(matches!(
            successor.dispose(&run.1, &ticket),
            Ok(Submission::New(status)) if status.target == run.1 && status.storage == "disposed"
        ));
        assert_eq!(
            disposer.operation(&ticket).unwrap().state,
            OperationState::Complete
        );
        assert_eq!(
            owner.manage(None, "list", "", json!({})).unwrap(),
            json!([])
        );
    });
    observer.during("subject-gone", check_sibling);
    drop(run);
    drop(independent);
    drop(sibling);
    observer.during("finished", || {});
}
