//! AC-02 with SDK-originated requests. The observer can only inject a fault
//! after a successful handshake with the real bridge for this generation.
use super::*;

const MANAGEMENT: Duration = Duration::from_secs(2);
const ARM: Duration = Duration::from_secs(3);

fn adapter() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/traffic_observer.py")
}

fn offline<'a>(owner: &'a Client, name: &str) -> Managed<'a> {
    let path = app("swift-uikit");
    let target = owner
        .launch_with_options(
            &path,
            &owner.inspect(&path).unwrap().build,
            name,
            &owner.reserve().unwrap(),
            appsim::LaunchOptions {
                offline: Some(true),
                ..Default::default()
            },
        )
        .unwrap();
    let run = Managed(owner, target);
    wait(owner, &run.1, true);
    run
}

fn armed(state: &Path, case: &str) {
    let marker = state.join(format!("traffic-ready-{case}"));
    let end = Instant::now() + ARM;
    while !marker.is_file() {
        assert!(Instant::now() < end, "observer failed to arm {case}");
        thread::sleep(Duration::from_millis(5));
    }
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python transport observer"]
fn invalid_frames_and_blocked_readers_leave_management_available() {
    let tmp = tempfile::tempdir().unwrap();
    let state = tmp.path().join("private-state");
    let other = client(tmp.path());
    let sibling = offline(&other, "neighbor");
    let mut independent = other.connect(&sibling.1).unwrap();
    let initial = independent.tree().unwrap();
    let (x, y) = center(&initial, "increment");
    independent
        .tap(&other.reserve().unwrap(), &initial.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&independent.tree().unwrap()), "1");

    let secret = credential();
    let reconnect =
        || Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone()).with_root(&state);
    let owner = reconnect();
    let run = offline(&owner, "traffic");
    let mut driver = owner.connect(&run.1).unwrap();
    let before = driver.tree().unwrap();
    assert_eq!(counter(&before), "0");
    let (x, y) = center(&before, "increment");

    // First prove that the SDK's own encoder refuses an oversized request
    // before transport, without poisoning an otherwise reusable connection.
    let ticket = owner.reserve().unwrap();
    let args = json!({"x":x,"y":y,"revision":before.geometry.revision,"padding":"x".repeat(65536)});
    assert_eq!(
        driver.call("touch", &ticket, args).unwrap_err().0,
        "oversize"
    );
    assert_eq!(counter(&driver.tree().unwrap()), "0");
    assert_eq!(
        owner.operation(&ticket).unwrap().state,
        OperationState::Reserved
    );
    assert_eq!(
        owner.cancel(&ticket).unwrap().state,
        OperationState::Canceled
    );

    // The test adapter can additionally damage a valid request in transit.
    // An uncorrelated outer error cannot prove whether a tap was delivered.
    let faulty = Client::new(adapter(), secret.clone()).with_root(&state);
    let interrupt = |case: &str, ticket: &str| {
        fs::write(state.join("traffic-case"), case).unwrap();
        let mut ui = faulty.connect(&run.1).unwrap();
        if case == "unread" {
            let error = ui.capture_at_scale(3).expect_err("unexpected capture");
            assert_eq!(error.0, "disconnected");
        } else {
            assert_eq!(
                ui.tap(ticket, &before.geometry, x, y).unwrap_err().0,
                "outcome_unknown"
            );
        }
        let report = fs::read(state.join(format!("traffic-ok-{case}"))).unwrap();
        let peaks: [u64; 4] = serde_json::from_slice(&report).unwrap();
        eprintln!("SDK traffic {case} supervisor delta and bridge peak (FDs, bytes) {peaks:?}");
    };
    for case in ["malformed", "oversized", "queue"] {
        let ticket = owner.reserve().unwrap();
        interrupt(case, &ticket);
        let fresh = reconnect();
        if case == "queue" {
            let end = Instant::now() + Duration::from_secs(5);
            loop {
                let op = fresh.operation(&ticket).unwrap();
                if op.state == OperationState::Rejected {
                    assert_eq!(op.result.unwrap()["error"], "deadline");
                    break;
                }
                assert_eq!(op.state, OperationState::Queued);
                assert!(Instant::now() < end, "expired queue did not drain");
                thread::sleep(Duration::from_millis(20));
            }
        } else {
            assert_eq!(
                fresh.operation(&ticket).unwrap().state,
                OperationState::Reserved
            );
            assert_eq!(
                fresh.cancel(&ticket).unwrap().state,
                OperationState::Canceled
            );
        }
        assert_eq!(
            counter(&fresh.connect(&run.1).unwrap().tree().unwrap()),
            "0"
        );
    }

    let ticket = owner.reserve().unwrap();
    let fresh = reconnect();
    thread::scope(|scope| {
        let partial = scope.spawn(|| interrupt("partial", &ticket));
        armed(&state, "partial");
        assert_eq!(counter(&driver.tree().unwrap()), "0");
        let blocked = scope.spawn(|| interrupt("unread", ""));
        armed(&state, "unread");
        let start = Instant::now();
        assert_eq!(fresh.status(&run.1).unwrap().stage, "running");
        assert!(start.elapsed() < MANAGEMENT);
        let start = Instant::now();
        assert_eq!(fresh.stop(&run.1).unwrap()["accepted"], true);
        assert!(start.elapsed() < MANAGEMENT);
        assert!(!partial.is_finished() && !blocked.is_finished());
        blocked.join().unwrap();
        partial.join().unwrap();
    });
    assert_eq!(
        fresh.operation(&ticket).unwrap().state,
        OperationState::Reserved
    );
    assert_eq!(
        fresh.cancel(&ticket).unwrap().state,
        OperationState::Canceled
    );
    recovery::reconcile_until_closed(&fresh, &run.1);
    let gone = Command::new(adapter())
        .env("APPSIM_RUST_ROOT", &state)
        .args(["gone", &run.1.instance, &run.1.generation])
        .stdin(Stdio::null())
        .status()
        .unwrap();
    assert!(gone.success(), "interrupted instance left resources behind");
    assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
    assert_eq!(counter(&independent.tree().unwrap()), "1");
}
