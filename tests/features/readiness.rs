//! Rejected admission and control must leave the corresponding tickets unused.
//! A live transport, a progressing UI probe and a usable surface are distinct.
use super::*;
use appsim::{transport::Timed, wire};
use serde_json::{Value, json};
use std::fs;
use std::io::BufReader;
use std::process::{Child, Command, Stdio};

fn offline() -> LaunchOptions {
    LaunchOptions {
        offline: Some(true),
        ..Default::default()
    }
}

fn unused(client: &Client, ticket: &str) {
    let receipt = client.operation(ticket).unwrap();
    assert_eq!(receipt.state, OperationState::Reserved);
    assert!(receipt.instance.is_none() && receipt.generation.is_none() && receipt.result.is_none());
}

#[test]
#[ignore = "requires APPSIM_CLI and the normal counter"]
fn rejected_changes_at_one_path_never_claim_the_ticket_or_name() {
    let home = tempfile::tempdir().unwrap();
    let owner = Client::new(std::env::var_os("APPSIM_CLI").unwrap(), credential())
        .with_root(home.path().join("state"));
    let path = home.path().join("Counter.app");
    fs::create_dir(&path).unwrap();
    // Build the disposable input from the owned binary and its source plist.
    // The shared build may be in use by other clients.
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let source = root.join("build/fixtures/normal/Counter.app/Counter");
    let executable = path.join("Counter");
    fs::copy(&source, &executable).unwrap();
    let binary = fs::read(&executable).unwrap();
    // This fixture is a thin little-endian Mach-O 64 executable. Only
    // replace its file type in the temporary input for the dylib case.
    assert_eq!(&binary[..4], b"\xcf\xfa\xed\xfe");
    assert_eq!(&binary[12..16], &2_u32.to_le_bytes());
    let mut dylib = binary.clone();
    dylib[12..16].copy_from_slice(&6_u32.to_le_bytes());
    let manifest = root.join("fixtures/Counter/Info.plist");
    let original = fs::read_to_string(&manifest).unwrap();
    let plist = path.join("Info.plist");
    fs::write(&plist, &original).unwrap();
    let build = owner.inspect(&path).unwrap().build;
    let ticket = owner.reserve().unwrap();
    let launch = || owner.launch_with_options(&path, &build, "retry", &ticket, offline());
    for (contents, image, code) in [
        (
            original.replace("normal", "inert"),
            binary.as_slice(),
            "build_changed",
        ),
        (
            original.replace("iPhoneSimulator", "iPhoneOS"),
            binary.as_slice(),
            "unsupported",
        ),
        ("<plist>".to_owned(), binary.as_slice(), "invalid_build"),
        (original.clone(), dylib.as_slice(), "invalid_build"),
        (original.clone(), &binary[..4], "invalid_build"),
    ] {
        fs::write(&plist, contents).unwrap();
        fs::write(&executable, image).unwrap();
        if code == "build_changed" {
            assert_ne!(owner.inspect(&path).unwrap().build, build);
        } else {
            assert_eq!(owner.inspect(&path).unwrap_err().0, code);
        }
        match launch() {
            Err(error) => assert_eq!(error.0, code),
            Ok(target) => {
                drop(Run {
                    owner,
                    target,
                    path,
                    build,
                    _home: home,
                });
                panic!("invalid input was admitted");
            }
        }
        unused(&owner, &ticket);
        assert_eq!(
            owner.manage(None, "list", "", json!({})).unwrap(),
            json!([])
        );
    }
    fs::write(&plist, &original).unwrap();
    fs::write(&executable, &binary).unwrap();
    assert_eq!(owner.inspect(&path).unwrap().build, build);
    let target = launch().unwrap();
    let run = Run {
        owner,
        target,
        path,
        build,
        _home: home,
    };
    assert_eq!(run.wait(true).build, run.build);
    assert_eq!(
        run.owner.operation(&ticket).unwrap().target().as_ref(),
        Some(&run.target)
    );
    assert_eq!(fs::read_to_string(plist).unwrap(), original);
    assert_eq!(fs::read_to_string(manifest).unwrap(), original);
    assert!(fs::read(executable).unwrap() == binary);
    assert!(fs::read(source).unwrap() == binary);
}

// The SDK always sends a valid hello. Use its framing helpers to put an
// incompatible peer on a dedicated bridge, bounded even on assertion failure.
struct Bridge(Child);

impl Drop for Bridge {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            let _ = self.0.kill();
        }
        let _ = self.0.wait();
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the normal counter"]
fn incompatible_hello_cannot_authorize_a_later_valid_touch() {
    let run = Run::start("normal/Counter.app", offline());
    run.wait(true);
    let mut observer = run
        .owner
        .grant(&run.target, "observer")
        .unwrap()
        .connect(&run.target)
        .unwrap();
    let tree = observer.tree().unwrap();
    let (x, y) = center(&tree, "increment");
    let grant = run
        .owner
        .manage(Some(&run.target), "grant", "", json!({"role":"driver"}))
        .unwrap();
    let auth = grant["auth"].as_str().unwrap();
    let binary = std::env::var_os("APPSIM_CLI").unwrap();
    let state = run._home.path().join("state");
    let driver = Client::new(&binary, auth.to_owned()).with_root(&state);
    let ticket = driver.reserve().unwrap();
    {
        let deadline = Some(Instant::now() + Duration::from_secs(5));
        let mut bridge = Bridge(
            Command::new(&binary)
                .arg("control")
                .env("APPSIM_RUST_ROOT", &state)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let mut input = Timed::private(bridge.0.stdin.take().unwrap()).unwrap();
        let mut output = BufReader::new(Timed::private(bridge.0.stdout.take().unwrap()).unwrap());
        input.until(deadline);
        output.get_mut().until(deadline);
        for (mut req, expected) in [
            (json!({"v":3,"id":"first","cmd":"hello"}), "incompatible"),
            (
                json!({"v":2,"id":"second","cmd":"touch","ticket":ticket,
                "args":{"x":x,"y":y,"revision":tree.geometry.revision}}),
                "hello_required",
            ),
        ] {
            req["auth"] = auth.into();
            req["instance"] = run.target.instance.clone().into();
            req["generation"] = run.target.generation.clone().into();
            wire::write(&mut input, &req).unwrap();
            let reply: Value = wire::read(&mut output, wire::REQUEST_LIMIT).unwrap();
            for field in ["id", "v", "instance", "generation", "ticket"] {
                assert!(reply[field] == req[field], "wrong binding for {field}");
            }
            assert_eq!(reply["error"], expected);
            assert!(reply.get("ok").is_none());
        }
    }
    unused(&driver, &ticket);
    await_label(&mut observer, "count", "0");
    let mut live = driver.connect(&run.target).unwrap();
    dispatched(live.tap(&ticket, &tree.geometry, x, y));
    await_label(&mut observer, "count", "1");
}

fn until(run: &Run, end: Instant, reached: impl Fn(&Status) -> bool) -> Status {
    loop {
        let status = run.owner.status(&run.target).unwrap();
        assert!(Instant::now() < end, "missed deadline at {}", status.health);
        if reached(&status) {
            return status;
        }
        assert_ne!(status.stage, "exited");
        thread::sleep(Duration::from_millis(50));
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and startup stall and missing surface counters"]
fn only_a_progressing_main_queue_refreshes_the_pre_readiness_probe() {
    let blocked = Run::start("stall-on-start/Counter.app", offline());
    let empty = Run::start("no-surface/Counter.app", offline());
    let observe = |run: &Run, other: &Run, health: &str| {
        startup::wait(
            &run.owner,
            &run.target,
            |s| s.health == health,
            || {
                other.owner.renew(&other.target, &other.ticket()).unwrap();
            },
        )
    };
    let stalled = observe(&blocked, &empty, "stalled");
    let first = observe(&empty, &blocked, "no_surface");
    for (run, status) in [(&blocked, &stalled), (&empty, &first)] {
        assert_eq!(status.stage, "starting");
        assert!(status.spawned_ms.unwrap() <= status.channel_ms.unwrap());
        assert!(status.interactive_ms.is_none());
        assert!(matches!(
            run.owner.renew(&run.target, &run.ticket()).unwrap(),
            Submission::New(lease) if lease.expires_ms > status.expires_ms
        ));
    }
    // Poll through a full persistence interval. The blocked app still owns
    // a channel, but silence cannot manufacture a successful UI probe.
    assert!(stalled.last_probe_ms.is_none());
    let probe = first.last_probe_ms.unwrap();
    let later = until(&empty, Instant::now() + Duration::from_secs(6), |s| {
        s.last_probe_ms.is_some_and(|now| now > probe)
    });
    assert_eq!(later.health, "no_surface");
    assert_eq!(later.channel_ms, first.channel_ms);
    let unchanged = blocked.owner.status(&blocked.target).unwrap();
    assert_eq!(unchanged.health, "stalled");
    assert_eq!(unchanged.channel_ms, stalled.channel_ms);
    assert_eq!(unchanged.last_probe_ms, stalled.last_probe_ms);
    for run in [&blocked, &empty] {
        let end = Instant::now() + Duration::from_millis(5_500);
        assert_eq!(run.owner.stop(&run.target).unwrap()["accepted"], true);
        let stopped = until(run, end, |s| s.stage == "exited");
        assert_eq!(stopped.reason.as_deref(), Some("requested"));
        assert_eq!(stopped.last_stage.as_deref(), Some("starting"));
        assert!(stopped.interactive_ms.is_none());
        assert_eq!(stopped.cleanup, "complete");
        assert!(stopped.stopping_ms.unwrap() <= stopped.confirmed_ms.unwrap());
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and normal and early exit counters"]
fn exit_evidence_separates_startup_failure_from_a_clean_in_app_exit() {
    let early = Run::start("exit-on-start/Counter.app", offline());
    let failed = early.wait(false);
    assert_eq!(failed.exit_kind.as_deref(), Some("nonzero"));
    assert_eq!(failed.last_stage.as_deref(), Some("starting"));
    assert!(failed.interactive_ms.is_none());
    assert!(failed.spawned_ms.unwrap() <= failed.stopping_ms.unwrap());
    assert!(failed.stopping_ms.unwrap() <= failed.confirmed_ms.unwrap());

    let run = Run::start("normal/Counter.app", offline());
    let ready = run.wait(true);
    let mut ui = run.owner.connect(&run.target).unwrap();
    let tree = ui.tree().unwrap();
    let (x, y) = center(&tree, "exit");
    let ticket = run.ticket();
    // Even a clean process exit cannot acknowledge a pending UI command.
    assert_eq!(
        ui.tap(&ticket, &tree.geometry, x, y).unwrap_err().0,
        "outcome_unknown"
    );
    let closed = run.wait(false);
    assert_eq!(closed.exit_kind.as_deref(), Some("normal"));
    assert_eq!(closed.last_stage.as_deref(), Some("running"));
    assert_eq!(closed.interactive_ms, ready.interactive_ms);
    assert_eq!(closed.fidelity.as_ref(), Some(&ui.hello["fidelity"]));
    assert_eq!(closed.exit.unwrap()["code"], 0);
    assert_eq!(
        run.owner.operation(&ticket).unwrap().state,
        OperationState::Unknown
    );
    assert!(
        [
            closed.started_ms.unwrap(),
            closed.spawned_ms.unwrap(),
            closed.channel_ms.unwrap(),
            closed.interactive_ms.unwrap(),
            closed.stopping_ms.unwrap(),
            closed.confirmed_ms.unwrap()
        ]
        .is_sorted()
    );
}
