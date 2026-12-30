//! Verify URL delivery from a separate observer, without echoing the payload.
use super::*;
use sha2::{Digest, Sha256};

struct Link {
    url: String,
    decoded: String,
    marker: String,
}

fn link() -> Link {
    let marker = credential();
    Link {
        url: format!(
            "appsim-launch://fixture/show?value=Caf%C3%A9%20%2B%26%2F%23%3D%252F%20{marker}&end=1"
        ),
        decoded: format!("Café +&/#=%2F {marker}"),
        marker,
    }
}

fn receipt(run: &Run, ticket: &str, link: &Link) {
    let op = run.owner.operation(ticket).unwrap();
    assert_eq!(op.state, OperationState::Complete);
    assert_eq!(op.target().as_ref(), Some(&run.target));
    assert!(
        !op.result
            .unwrap()
            .to_string()
            .contains(link.marker.as_str()),
        "URL data in operation receipt"
    );
}

fn observe(run: &Run, events: &str, payload: Option<&Link>) {
    let viewer = run.owner.grant(&run.target, "observer").unwrap();
    let mut ui = viewer.connect(&run.target).unwrap();
    assert_eq!(ui.hello["offline"], true);
    let digest = |value: &str| format!("{:x}", Sha256::digest(value.as_bytes()));
    let (raw, decoded) = match payload {
        None => ("none".to_owned(), "none".to_owned()),
        Some(link) => (digest(&link.url), digest(&link.decoded)),
    };
    let expected = [
        ("events", events),
        ("raw", raw.as_str()),
        ("value", decoded.as_str()),
    ];
    let deadline = Instant::now() + Duration::from_secs(4);
    let mut settled = None;
    loop {
        let tree = ui.tree().unwrap();
        let matches = expected.iter().all(|&(id, label)| {
            tree.nodes
                .iter()
                .filter(|n| n["id"] == id)
                .map(|n| n["label"].as_str())
                .eq([Some(label)])
        });
        // A late second callback changes the scene's cumulative event list.
        if matches {
            if settled.get_or_insert_with(Instant::now).elapsed() >= Duration::from_millis(250) {
                return;
            }
        } else {
            assert!(
                settled.is_none(),
                "delivery changed after matching {events}"
            );
        }
        assert!(Instant::now() < deadline, "expected delivery {events}");
        thread::sleep(Duration::from_millis(30));
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the launch URL scene fixture"]
fn scene_receives_each_launch_intent_once_and_never_inherits_it() {
    let home = tempfile::tempdir().unwrap();
    let owner = Client::new(std::env::var_os("APPSIM_CLI").unwrap(), credential())
        .with_root(home.path().join("state"));
    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("build/fixtures/launch-url-scene/Counter.app");
    let inspected = owner.inspect(&path).unwrap();
    assert_eq!(inspected.supports_initial_url, Some(true));
    let build = inspected.build;
    let options = LaunchOptions {
        offline: Some(true),
        ..Default::default()
    };
    let ticket = owner.reserve().unwrap();
    let launch = |url: &str| owner.launch_with_url(&path, &build, "sdk", &ticket, options, url);
    for (url, code) in [
        ("appsim-launch://fixture/bad path", "invalid_request"),
        ("appsim-launch://fixture/%2", "invalid_request"),
        ("appsim-launch://name@fixture", "invalid_request"),
        ("https://fixture.invalid/", "unsupported"),
        ("unregistered://fixture", "unsupported"),
    ] {
        match launch(url) {
            Err(error) => assert!(error.0 == code, "expected {code}"),
            Ok(target) => {
                drop(Run {
                    owner,
                    target,
                    path,
                    build,
                    _home: home,
                });
                panic!("unexpected admission");
            }
        }
        assert_eq!(
            owner.operation(&ticket).unwrap().state,
            OperationState::Reserved
        );
    }

    let (cold, warm, next) = (link(), link(), link());
    let target = launch(&cold.url).unwrap();
    let mut run = Run {
        owner,
        target,
        path,
        build,
        _home: home,
    };
    run.wait(true);
    observe(&run, "scene", Some(&cold));
    let repeat = |url: &str| {
        run.owner
            .launch_with_url(&run.path, &run.build, "sdk", &ticket, options, url)
    };
    assert_eq!(repeat(&cold.url).unwrap(), run.target);
    assert_eq!(repeat(&warm.url).unwrap_err().0, "conflict");
    receipt(&run, &ticket, &cold);
    observe(&run, "scene", Some(&cold));

    let mut driver = run.owner.connect(&run.target).unwrap();
    let open = run.ticket();
    dispatched(driver.open(&open, &warm.url));
    observe(&run, "scene scene.open", Some(&warm));
    assert!(matches!(driver.open(&open, &warm.url).unwrap(),
        Submission::Prior(receipt) if receipt.state == OperationState::Complete));
    receipt(&run, &open, &warm);
    observe(&run, "scene scene.open", Some(&warm));
    drop(driver);

    let first = run.target.clone();
    run.restart(LaunchOptions::default());
    assert_eq!(run.target.instance, first.instance);
    assert_ne!(run.target.generation, first.generation);
    observe(&run, "idle", None);

    let previous = run.target.clone();
    run.owner.stop(&previous).unwrap();
    run.wait(false);
    let ticket = run.ticket();
    let relaunch = |url: &str| {
        run.owner.relaunch_with_url(
            &previous,
            &run.path,
            &run.build,
            &ticket,
            LaunchOptions::default(),
            url,
        )
    };
    match relaunch("unregistered://fixture") {
        Err(error) => assert_eq!(error.0, "unsupported"),
        Ok(target) => {
            run.target = target;
            panic!("unexpected relaunch");
        }
    }
    assert_eq!(
        run.owner.operation(&ticket).unwrap().state,
        OperationState::Reserved
    );
    assert_eq!(run.owner.status(&previous).unwrap().stage, "exited");
    run.target = relaunch(&next.url).unwrap();
    run.wait(true);
    assert_eq!(run.target.instance, previous.instance);
    assert_ne!(run.target.generation, previous.generation);
    assert_eq!(relaunch(&next.url).unwrap(), run.target);
    assert_eq!(relaunch(&cold.url).unwrap_err().0, "conflict");
    receipt(&run, &ticket, &next);
    observe(&run, "scene", Some(&next));
    assert_eq!(run.owner.inspect(&run.path).unwrap().build, run.build);
}
