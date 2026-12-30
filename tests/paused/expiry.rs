//! The JSON and Rust drivers share one external fault observer. No SDK
//! client needs to know how reservations or terminal receipts are stored.
use super::*;
use std::process::{Child, ChildStdout};

struct Observer {
    child: Child,
    events: BufReader<ChildStdout>,
}

impl Observer {
    fn start(root: &Path, target: &Target, cause: &str, tickets: [&str; 3]) -> Self {
        let mut child = Command::new("python3")
            .args(["-I", "-B"])
            .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/expired_tickets.py"))
            .arg("--observe")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let events = BufReader::new(child.stdout.take().unwrap());
        let mut observer = Self { child, events };
        let config = json!({
            "root":root.join("private-state"), "instance":target.instance,
            "generation":target.generation, "cause":cause, "tickets":tickets
        });
        writeln!(observer.child.stdin.as_mut().unwrap(), "{config}").unwrap();
        observer.expect("invalidated");
        observer
    }

    fn expect(&mut self, phase: &str) {
        let mut event = String::new();
        self.events.read_line(&mut event).unwrap();
        assert_eq!(event.trim_end(), phase);
    }

    fn advance(&mut self) {
        writeln!(self.child.stdin.as_mut().unwrap(), "next").unwrap();
    }
}

impl Drop for Observer {
    fn drop(&mut self) {
        drop(self.child.stdin.take());
        let result = self.child.wait();
        if !thread::panicking() {
            assert!(result.unwrap().success(), "reservation observer failed");
        }
    }
}

fn offline<'a>(owner: &'a Client, name: &str) -> Managed<'a> {
    let path = app("normal");
    let build = owner.inspect(&path).unwrap().build;
    let options = appsim::LaunchOptions {
        offline: Some(true),
        ..Default::default()
    };
    let target = owner
        .launch_with_options(&path, &build, name, &owner.reserve().unwrap(), options)
        .unwrap();
    let run = Managed(owner, target);
    wait(owner, &run.1, true);
    run
}

fn exercise(cause: &str) {
    let root = tempfile::Builder::new()
        .prefix("appsim-expiry-")
        .tempdir()
        .unwrap();
    let other = client(root.path());
    let sibling = offline(&other, "sibling");
    let mut independent = other.connect(&sibling.1).unwrap();
    let first = independent.tree().unwrap();
    let (x, y) = center(&first, "increment");
    independent
        .tap(&other.reserve().unwrap(), &first.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&independent.tree().unwrap()), "1");

    let owner = client(root.path());
    let subject = offline(&owner, "subject");
    let mut driver = owner.connect(&subject.1).unwrap();
    let tree = driver.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    assert_eq!(counter(&tree), "0");
    // Reserve runs maintenance, so allocate all three before simulating expiry.
    let unused = owner.reserve().unwrap();
    let valid = owner.reserve().unwrap();
    let queued = owner.reserve().unwrap();
    let mut observer = Observer::start(root.path(), &subject.1, cause, [&unused, &valid, &queued]);
    assert_eq!(owner.operation(&unused).unwrap_err().0, "expired");
    assert_eq!(owner.cancel(&unused).unwrap_err().0, "expired");
    assert_eq!(
        driver.tap(&unused, &tree.geometry, x, y).unwrap_err().0,
        "expired"
    );
    assert_eq!(owner.operation(&unused).unwrap_err().0, "expired");
    assert_eq!(
        owner.cancel(&valid).unwrap().state,
        OperationState::Canceled
    );
    assert_eq!(
        driver.tap(&valid, &tree.geometry, x, y).unwrap_err().0,
        "canceled"
    );

    let result = thread::scope(|scope| {
        let gate = Barrier::new(root.path(), "queued");
        let tap = scope.spawn(|| driver.tap(&queued, &tree.geometry, x, y));
        gate.reached();
        observer.advance();
        observer.expect("queued-expired");
        assert_eq!(
            owner.operation(&queued).unwrap().state,
            OperationState::Queued
        );
        let canceled = owner.cancel(&queued).unwrap();
        assert_eq!(canceled.state, OperationState::Canceled);
        assert_eq!(canceled.target().as_ref(), Some(&subject.1));
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        drop(gate);
        tap.join().unwrap()
    });
    assert_eq!(result.unwrap_err().0, "canceled");
    assert_eq!(counter(&driver.tree().unwrap()), "0");
    observer.advance();
    observer.expect("verified");
    owner.reserve().unwrap();
    observer.advance();
    drop(observer);
    for ticket in [&valid, &queued] {
        assert_eq!(
            owner.operation(ticket).unwrap().state,
            OperationState::Canceled
        );
    }
    drop(driver);
    drop(subject);
    assert_eq!(counter(&independent.tree().unwrap()), "1");
    assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
}

#[test]
#[ignore = "requires the debug engine with test-hooks and the external ticket observer"]
fn expired_reservation() {
    exercise("elapsed");
}

#[test]
#[ignore = "requires the debug engine with test-hooks and the external ticket observer"]
fn reservation_from_an_earlier_boot() {
    exercise("previous-boot");
}
