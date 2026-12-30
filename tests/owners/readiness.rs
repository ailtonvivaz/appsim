//! Match the real startup and stop deadlines with one independent, idle sibling.
//! Only the inventory observer checks the retired processes and storage.
use super::*;
use appsim::Status;

const STOP_LIMIT: Duration = Duration::from_millis(5_500);
const RENEW_EVERY: Duration = Duration::from_secs(8);

fn launch<'a>(sdk: &'a Client, mode: &str) -> Managed<'a> {
    let path = app(mode);
    let build = sdk.inspect(&path).unwrap().build;
    let target = sdk
        .launch(&path, &build, mode, &sdk.reserve().unwrap())
        .unwrap();
    Managed(sdk, target)
}

fn until(run: &Managed<'_>, limit: Duration, reached: impl Fn(&Status) -> bool) -> Status {
    let end = Instant::now() + limit;
    loop {
        let status = run.0.status(&run.1).unwrap();
        assert!(
            Instant::now() < end,
            "missed {limit:?} deadline: {status:?}"
        );
        if reached(&status) {
            return status;
        }
        assert_ne!(status.stage, "exited", "{status:?}");
        thread::sleep(Duration::from_millis(50));
    }
}

fn pending_surface(run: &Managed<'_>, check_sibling: &mut impl FnMut()) -> Status {
    let pending = startup::wait(run.0, &run.1, |s| s.health == "no_surface", check_sibling);
    assert_eq!(pending.stage, "starting");
    assert!(pending.interactive_ms.is_none());
    assert!(pending.channel_ms.unwrap() <= pending.last_probe_ms.unwrap());
    pending
}

fn stop(run: &Managed<'_>) -> Status {
    assert_eq!(run.0.stop(&run.1).unwrap()["accepted"], true);
    let final_state = until(run, STOP_LIMIT, |s| s.stage == "exited");
    assert_eq!(final_state.reason.as_deref(), Some("requested"));
    assert_eq!(final_state.last_stage.as_deref(), Some("running"));
    assert_eq!(final_state.cleanup, "complete");
    assert_eq!(final_state.storage, "retained");
    final_state
}

fn retire(root: &Path, run: Managed<'_>) {
    let target = run.1.clone();
    drop(run);
    let status = Command::new(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/disposal_observer.py"),
    )
    .env("APPSIM_RUST_ROOT", root.join("private-state"))
    .args(["verify", &target.instance, &target.generation])
    .stdin(Stdio::null())
    .status()
    .unwrap();
    assert!(status.success(), "process, endpoint or storage residue");
}

fn delayed_surface(root: &Path, owner: &Client, check_sibling: &mut impl FnMut()) {
    let run = launch(owner, "delayed");
    let before = pending_surface(&run, check_sibling);
    let ready = startup::wait(
        owner,
        &run.1,
        |s| s.health == "interactive",
        &mut *check_sibling,
    );
    assert_eq!(ready.stage, "running");
    assert_eq!(ready.channel_ms, before.channel_ms);
    assert!(ready.interactive_ms.unwrap() >= before.last_probe_ms.unwrap());
    let mut ui = owner.connect(&run.1).unwrap();
    let settled = ui.call("settle", "", json!({"quiet_ms": 200})).unwrap();
    assert_eq!(settled["stable"], true);
    assert!(settled["elapsed_ms"].as_u64().unwrap() >= 200);
    let tree = ui.tree().unwrap();
    assert!(!tree.partial);
    assert_eq!(settled["revision"], tree.revision);
    assert_eq!(counter(&tree), "0");
    drop(ui);
    let exited = stop(&run);
    assert_eq!(exited.interactive_ms, ready.interactive_ms);
    retire(root, run);
}

fn stalled_after_readiness(root: &Path, owner: &Client, check_sibling: &mut impl FnMut()) {
    let run = launch(owner, "ignore-stop");
    let ready = startup::wait(
        owner,
        &run.1,
        |s| s.health == "interactive",
        &mut *check_sibling,
    );
    let mut ui = owner.connect(&run.1).unwrap();
    let tree = ui.tree().unwrap();
    let (x, y) = center(&tree, "stall");
    let ticket = owner.reserve().unwrap();
    assert_eq!(
        ui.tap(&ticket, &tree.geometry, x, y).unwrap_err().0,
        "outcome_unknown"
    );
    let stalled = until(&run, Duration::from_secs(6), |s| s.health == "stalled");
    assert_eq!(stalled.stage, "running");
    assert_eq!(stalled.interactive_ms, ready.interactive_ms);
    assert!(stalled.last_probe_ms.unwrap() >= ready.interactive_ms.unwrap());
    check_sibling();
    let exited = stop(&run);
    assert_eq!(exited.exit_kind.as_deref(), Some("forced"));
    let exit = exited.exit.unwrap();
    assert_eq!(exit["forced"], true);
    assert_eq!(exit["signal"], libc::SIGKILL);
    let elapsed = exited.confirmed_ms.unwrap() - exited.stopping_ms.unwrap();
    assert!(
        (3_000..5_500).contains(&elapsed),
        "forced stop took {elapsed} ms"
    );
    assert_eq!(
        owner.operation(&ticket).unwrap().state,
        OperationState::Unknown
    );
    drop(ui);
    retire(root, run);
}

fn missing_surface(root: &Path, owner: &Client, check_sibling: &mut impl FnMut()) {
    let run = launch(owner, "no-surface");
    let pending = pending_surface(&run, check_sibling);
    assert!(matches!(owner.connect(&run.1), Err(ClientError(code)) if code == "not_ready"));
    // Extend both leases past the fixed startup deadline. Keep the same
    // observation window and renewal cadence as the independent client.
    let end = Instant::now() + Duration::from_secs(128);
    let mut renew_at = Instant::now() + RENEW_EVERY;
    let mut renewals = 0;
    let exited = loop {
        let status = owner.status(&run.1).unwrap();
        assert!(Instant::now() < end, "launch did not expire: {status:?}");
        assert!(status.interactive_ms.is_none());
        assert_eq!(status.started_ms, pending.started_ms);
        if status.stage == "exited" {
            break status;
        }
        if Instant::now() >= renew_at && renewals < 14 && status.stage == "starting" {
            let receipt = owner.renew(&run.1, &owner.reserve().unwrap()).unwrap();
            assert!(
                matches!(receipt, Submission::New(lease) if lease.expires_ms > status.expires_ms)
            );
            check_sibling();
            renewals += 1;
            renew_at = Instant::now() + RENEW_EVERY;
        }
        thread::sleep(Duration::from_millis(250));
    };
    let started = pending.started_ms.unwrap();
    assert_eq!(exited.reason.as_deref(), Some("launch_timeout"));
    assert_eq!(exited.last_stage.as_deref(), Some("starting"));
    assert!(exited.stopping_ms.unwrap() >= started + 120_000);
    assert!(exited.confirmed_ms.unwrap() < started + 126_000);
    assert!(exited.expires_ms > exited.stopping_ms.unwrap());
    assert_eq!(exited.cleanup, "complete");
    assert_eq!(exited.storage, "retained");
    retire(root, run);
}

#[test]
#[ignore = "requires APPSIM_CLI, owned fixtures, Python observer and real 120-second startup budget"]
fn delayed_surface_stall_and_launch_timeout_preserve_a_healthy_sibling() {
    let root = tempfile::tempdir().unwrap();
    let owner = client(root.path());
    let other = client(root.path());
    let sibling = launch(&other, "swift-uikit");
    let initial = wait(&other, &sibling.1, true);
    let mut ui = other.connect(&sibling.1).unwrap();
    let tree = ui.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    ui.tap(&other.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    let mut check_sibling = || {
        let status = other.status(&sibling.1).unwrap();
        assert_eq!(status.health, "interactive");
        assert_eq!(status.interactive_ms, initial.interactive_ms);
        assert_eq!(counter(&ui.tree().unwrap()), "1");
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
    };
    check_sibling();
    delayed_surface(root.path(), &owner, &mut check_sibling);
    check_sibling();
    stalled_after_readiness(root.path(), &owner, &mut check_sibling);
    check_sibling();
    missing_surface(root.path(), &owner, &mut check_sibling);
    check_sibling();
    drop(ui);
    stop(&sibling);
    retire(root.path(), sibling);
}
