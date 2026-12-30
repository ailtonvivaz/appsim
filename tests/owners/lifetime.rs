//! Exercise real owner process loss using the same client-only test binary.
//! The coordinator retains recovery authority and never extends a lost lease.

use super::*;
use std::fs;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::Child;

const WORKER: &str = "APPSIM_TEST_LEASE_OWNER";
const CASE: &str = "lifetime::owner_loss_expires_during_startup_and_after_readiness";
const RENEW_EVERY: Duration = Duration::from_secs(8);
const STARTUP: Duration = Duration::from_secs(120);
const LEASE_MS: u64 = 30_000;
// Match the real-process lease suite's exit and observation limits.
const EXIT_WINDOW_MS: u64 = 6_000;
const OBSERVATION_LIMIT: Duration = Duration::from_secs(38);

fn sdk(root: &Path, auth: String) -> Client {
    Client::new(std::env::var_os("APPSIM_CLI").unwrap(), auth).with_root(root.join("private-state"))
}

fn ready(root: &Path, mode: &str) -> PathBuf {
    root.join(format!("owner-ready-{mode}"))
}

#[derive(serde::Deserialize)]
struct Launch {
    root: PathBuf,
    mode: String,
    auth: String,
    ticket: String,
}

fn owner_process() {
    let mut input = std::io::stdin().lock();
    let mut line = String::new();
    input.read_line(&mut line).unwrap();
    let launch: Launch = serde_json::from_str(&line).unwrap();
    let health = match launch.mode.as_str() {
        "no-surface" => "no_surface",
        "swift-uikit" => "interactive",
        _ => panic!("unknown fixture"),
    };
    let owner = sdk(&launch.root, launch.auth);
    let path = app(&launch.mode);
    let build = owner.inspect(&path).unwrap().build;
    let run = Managed(
        &owner,
        owner
            .launch(&path, &build, &launch.mode, &launch.ticket)
            .unwrap(),
    );
    let admitted = owner.status(&run.1).unwrap();
    assert_eq!(admitted.started_ms.unwrap() + LEASE_MS, admitted.expires_ms);
    let deadline = Instant::now() + STARTUP;
    let mut renew_at = Instant::now() + RENEW_EVERY;
    loop {
        let status = owner.status(&run.1).unwrap();
        assert!(status.stage != "exited" && Instant::now() < deadline);
        let reached = status.health == health;
        if reached || Instant::now() >= renew_at {
            assert!(matches!(
                owner.renew(&run.1, &owner.reserve().unwrap()).unwrap(),
                Submission::New(lease) if lease.expires_ms > status.expires_ms
            ));
            renew_at = Instant::now() + RENEW_EVERY;
        }
        if reached {
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
    // Acknowledge only after the last request bridge exited. Keep the lease
    // owner alive until its parent interrupts it or closes the private pipe.
    fs::File::create_new(ready(&launch.root, &launch.mode)).unwrap();
    line.clear();
    input.read_line(&mut line).unwrap();
}

struct Owner<'a> {
    child: Child,
    recovery: &'a Client,
    ticket: String,
    target: Option<Target>,
}

impl Drop for Owner<'_> {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            // A panic before the handshake can leave a transient request in
            // this child's dedicated group. Supervisors own separate groups.
            let pid = self.child.id() as i32;
            if pid > 1 && unsafe { libc::getpgid(pid) } == pid {
                let _ = unsafe { libc::killpg(pid, libc::SIGKILL) };
            }
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
        let target = self
            .target
            .take()
            .or_else(|| self.recovery.operation(&self.ticket).ok()?.target())
            .or_else(|| self.recovery.cancel(&self.ticket).ok()?.target());
        if let Some(target) = target {
            drop(Managed(self.recovery, target));
        }
    }
}

fn lose_owner(root: &Path, mode: &str) {
    let auth = credential();
    let recovery = sdk(root, auth.clone());
    let ticket = recovery.reserve().unwrap();
    let child = Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", CASE])
        .env(WORKER, "1")
        .process_group(0)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut owner = Owner {
        child,
        recovery: &recovery,
        ticket,
        target: None,
    };
    let request = json!({"root":root,"mode":mode,"auth":auth,"ticket":owner.ticket});
    writeln!(owner.child.stdin.as_mut().unwrap(), "{request}").unwrap();
    let deadline = Instant::now() + STARTUP;
    while !ready(root, mode).is_file() {
        assert!(
            owner.child.try_wait().unwrap().is_none(),
            "{mode} owner exited early"
        );
        assert!(
            Instant::now() < deadline,
            "{mode} did not reach its launch phase"
        );
        thread::sleep(Duration::from_millis(50));
    }
    let target = recovery.operation(&owner.ticket).unwrap().target().unwrap();
    owner.target = Some(target.clone());
    let observer = recovery.grant(&target, "observer").unwrap();
    let before = observer.status(&target).unwrap();
    let denied = observer.reserve().unwrap();
    assert_eq!(observer.renew(&target, &denied).unwrap_err().0, "denied");
    observer.cancel(&denied).unwrap();
    let mut reader = if mode == "no-surface" {
        assert_eq!(before.stage, "starting");
        assert_eq!(before.health, "no_surface");
        assert!(before.interactive_ms.is_none());
        assert!(matches!(observer.connect(&target),Err(ClientError(code)) if code == "not_ready"));
        None
    } else {
        assert_eq!(before.stage, "running");
        assert_eq!(before.health, "interactive");
        assert!(before.interactive_ms.is_some());
        let mut ui = observer.connect(&target).unwrap();
        assert_eq!(counter(&ui.tree().unwrap()), "0");
        Some(ui)
    };
    assert!(owner.child.try_wait().unwrap().is_none());
    owner.child.kill().unwrap();
    assert_eq!(owner.child.wait().unwrap().signal(), Some(libc::SIGKILL));

    // Read status throughout both phases. A live tree requires a surface.
    // Leave the same connection open even when approaching the expiry race.
    let lost = Instant::now();
    let mut samples = 0;
    let exited = loop {
        let status = observer.status(&target).unwrap();
        assert!(
            lost.elapsed() < OBSERVATION_LIMIT,
            "{mode} failed to expire"
        );
        assert_eq!(status.expires_ms, before.expires_ms);
        assert_eq!(status.interactive_ms, before.interactive_ms);
        assert!(!status.reconcile_required);
        if status.stage == "exited" {
            break status;
        }
        if lost.elapsed() < Duration::from_millis(LEASE_MS - EXIT_WINDOW_MS) {
            if let Some(ui) = &mut reader {
                assert_eq!(counter(&ui.tree().unwrap()), "0");
            }
            samples += 1;
        }
        thread::sleep(Duration::from_millis(350));
    };
    assert!(samples > 10);
    assert_eq!(exited.reason.as_deref(), Some("owner_expired"));
    assert_eq!(exited.last_stage.as_deref(), Some(before.stage.as_str()));
    assert_eq!(exited.cleanup, "complete");
    assert_eq!(exited.storage, "retained");
    assert!(exited.stopping_ms.unwrap() >= before.expires_ms);
    assert!(
        (before.expires_ms..before.expires_ms + EXIT_WINDOW_MS)
            .contains(&exited.confirmed_ms.unwrap())
    );
    if let Some(mut ui) = reader {
        assert_eq!(ui.tree().unwrap_err().0, "not_ready");
    }
    assert!(matches!(observer.connect(&target),Err(ClientError(code)) if code == "not_ready"));
    let late = recovery.reserve().unwrap();
    assert_eq!(recovery.renew(&target, &late).unwrap_err().0, "not_running");
    recovery.cancel(&late).unwrap();
    // Reuse the independent inventory observer before any active cleanup.
    let gone = Command::new(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/request_observer.py"),
    )
    .env("APPSIM_RUST_ROOT", root.join("private-state"))
    .args(["gone", &target.instance, &target.generation])
    .stdin(Stdio::null())
    .status()
    .unwrap();
    assert!(gone.success(), "processes or endpoints remain for {mode}");
}

#[test]
#[ignore = "real 30-second leases, requires APPSIM_CLI, owned fixtures and Python test observer"]
fn owner_loss_expires_during_startup_and_after_readiness() {
    if std::env::var_os(WORKER).is_some() {
        return owner_process();
    }
    let root = tempfile::tempdir().unwrap();
    let other = client(root.path());
    let path = app("swift-uikit");
    let build = other.inspect(&path).unwrap().build;
    let sibling = Managed(
        &other,
        other
            .launch(&path, &build, "sibling", &other.reserve().unwrap())
            .unwrap(),
    );
    let first = wait(&other, &sibling.1, true);
    let mut viewer = other
        .grant(&sibling.1, "observer")
        .unwrap()
        .connect(&sibling.1)
        .unwrap();
    let tree = viewer.tree().unwrap();
    drop(viewer);
    let mut ui = other.connect(&sibling.1).unwrap();
    let (x, y) = center(&tree, "increment");
    ui.tap(&other.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&ui.tree().unwrap()), "1");

    thread::scope(|scope| {
        let starting = scope.spawn(|| lose_owner(root.path(), "no-surface"));
        let running = scope.spawn(|| lose_owner(root.path(), "swift-uikit"));
        let mut renew_at = Instant::now() + RENEW_EVERY;
        let mut expires = first.expires_ms;
        while !starting.is_finished() || !running.is_finished() {
            if Instant::now() >= renew_at {
                let Submission::New(lease) =
                    other.renew(&sibling.1, &other.reserve().unwrap()).unwrap()
                else {
                    panic!("new renewal returned a previous receipt")
                };
                assert!(lease.expires_ms > expires);
                expires = lease.expires_ms;
                assert_eq!(counter(&ui.tree().unwrap()), "1");
                renew_at = Instant::now() + RENEW_EVERY;
            }
            thread::sleep(Duration::from_millis(150));
        }
        starting.join().unwrap();
        running.join().unwrap();
        assert!(expires > first.expires_ms);
    });
    assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
    assert_eq!(counter(&ui.tree().unwrap()), "1");
}
