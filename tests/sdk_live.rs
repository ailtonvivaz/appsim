//! Exercise typed controls against packaged, offline apps through APPSIM_CLI.
use appsim::{
    CameraPosition, Client, ConsoleEvent, ConsoleLevel, ConsoleSource, Control, Dispatch, Hit,
    Language, LaunchOptions, OperationState, Permission, PermissionState, PointerPhase, Submission,
    Target, credential, pointer_id,
};
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

struct Phone {
    owner: Client,
    target: Target,
    _home: tempfile::TempDir,
}

#[path = "owners/startup.rs"]
mod startup;

fn wait_for(description: &str, mut observed: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(12);
    while !observed() {
        assert!(Instant::now() < end, "timed out waiting for {description}");
        thread::sleep(Duration::from_millis(40));
    }
}

fn dispatched(reply: appsim::Result<Submission<Dispatch>>) {
    assert!(matches!(reply.unwrap(), Submission::New(d) if d.dispatched && d.sequence > 0));
}

impl Phone {
    fn launch(fixture: &str, options: LaunchOptions) -> Self {
        let home = tempfile::tempdir().unwrap();
        let owner = Client::new(
            std::env::var_os("APPSIM_CLI").expect("supply a separately built engine"),
            credential(),
        )
        .with_root(home.path().join("state"));
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("build/fixtures")
            .join(fixture)
            .join("Counter.app");
        let build = owner.inspect(&path).unwrap().build;
        let options = LaunchOptions {
            offline: Some(true),
            language: Some(Language::English),
            ..options
        };
        let target = owner
            .launch_with_options(&path, &build, "live", &owner.reserve().unwrap(), options)
            .unwrap();
        let phone = Self {
            owner,
            target,
            _home: home,
        };
        startup::wait(
            &phone.owner,
            &phone.target,
            |status| {
                assert_eq!(status.offline, Some(true));
                assert_eq!(status.console_level, options.console_level);
                if let Some(enabled) = options.synthetic_camera {
                    assert_eq!(status.synthetic_camera, Some(enabled));
                }
                status.health == "interactive"
            },
            || {},
        );
        phone
    }

    fn control(&self) -> Control {
        self.owner.connect(&self.target).unwrap()
    }

    fn observer(&self) -> Control {
        self.owner
            .grant(&self.target, "observer")
            .unwrap()
            .connect(&self.target)
            .unwrap()
    }

    fn ticket(&self) -> String {
        self.owner.reserve().unwrap()
    }

    fn press(&self, ui: &mut Control, identifier: &str) {
        let point = ui
            .wait_for_target(identifier, Duration::from_secs(5))
            .unwrap();
        dispatched(ui.tap(&self.ticket(), &point.geometry, point.x, point.y));
    }
}

impl Drop for Phone {
    fn drop(&mut self) {
        let _ = self.owner.stop(&self.target);
        let end = Instant::now() + Duration::from_secs(15);
        while Instant::now() < end {
            if let Ok(status) = self.owner.reconcile(&self.target) {
                if status.storage == "disposed" {
                    return;
                }
                if status.cleanup == "complete"
                    && let Ok(disposer) = self.owner.grant(&self.target, "dispose")
                    && let Ok(ticket) = disposer.reserve()
                {
                    let _ = disposer.dispose(&self.target, &ticket);
                }
            }
            thread::sleep(Duration::from_millis(50));
        }
        assert!(thread::panicking(), "fixture disposal unconfirmed");
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the Adjustable fixture"]
fn a_stable_screenshot_matches_an_independent_scaled_capture() {
    let phone = Phone::launch("adjustable", LaunchOptions::default());
    let mut observer = phone.observer();
    assert_eq!(observer.can_drive().unwrap(), Some(false));
    let quiet = Duration::from_millis(150);
    let started = Instant::now();
    let image = observer
        .wait_for_stable_screenshot(2, quiet, Duration::from_secs(6))
        .unwrap();
    assert!(started.elapsed() >= quiet);
    let direct = phone.control().capture_at_scale(2).unwrap();
    assert_eq!(image.scale, 2);
    assert_eq!(image.geometry.revision, direct.geometry.revision);
    assert_eq!(image.geometry.width, direct.geometry.width);
    assert_eq!(image.geometry.height, direct.geometry.height);
    assert!(image.png == direct.png);
}

#[test]
#[ignore = "requires APPSIM_CLI and the VisualMotion fixture"]
fn a_stable_screenshot_waits_for_pixels_even_when_the_tree_never_changes() {
    let phone = Phone::launch("visual-motion", LaunchOptions::default());
    let mut ui = phone.control();
    let mut observer = phone.observer();
    let quiet = Duration::from_millis(240);
    let timeout = Duration::from_secs(6);
    observer.wait_for_target("freeze", timeout).unwrap();
    let tree = observer.tree().unwrap();
    assert!(!tree.partial && !tree.scrolling && !tree.transitioning);
    let moving = observer.capture().unwrap();
    wait_for("the running animation", || {
        observer.capture().unwrap().png != moving.png
    });
    let error = observer
        .wait_for_stable_screenshot(1, quiet, Duration::from_secs(1))
        .unwrap_err();
    assert_eq!(error.0, "deadline");
    assert_eq!(observer.tree().unwrap().revision, tree.revision);

    phone.press(&mut ui, "freeze");
    let frozen = observer
        .wait_for_stable_screenshot(1, quiet, timeout)
        .unwrap();
    let mut reader = png::Decoder::new(std::io::Cursor::new(&frozen.png))
        .read_info()
        .unwrap();
    let mut pixels = vec![0; reader.output_buffer_size().unwrap()];
    let info = reader.next_frame(&mut pixels).unwrap();
    assert_eq!(info.bit_depth, png::BitDepth::Eight);
    let channels = match info.color_type {
        png::ColorType::Rgb => 3,
        png::ColorType::Rgba => 4,
        _ => panic!("expected an RGB capture"),
    };
    let center = (info.height / 2) as usize * info.line_size + (info.width / 2) as usize * channels;
    assert!(pixels[center..center + 3] == [12, 148, 112]);

    // The finite animation lasts 800 ms and returns to the identical frame.
    let started = Instant::now();
    phone.press(&mut ui, "once");
    let final_image = observer
        .wait_for_stable_screenshot(1, quiet, timeout)
        .unwrap();
    assert!(started.elapsed() >= Duration::from_millis(800));
    assert_eq!(observer.tree().unwrap().revision, tree.revision);
    assert_eq!(final_image.geometry.revision, frozen.geometry.revision);
    assert!(final_image.png == frozen.png);
}

#[test]
#[ignore = "requires APPSIM_CLI and the Microphone fixture"]
fn the_microphone_is_unavailable_without_an_offline_opt_in() {
    let phone = Phone::launch("microphone", LaunchOptions::default());
    let mut observer = phone.observer();
    let status = phone.owner.status(&phone.target).unwrap();
    assert_eq!(status.synthetic_microphone, Some(false));
    assert_eq!(observer.hello["synthetic_microphone"], false);
    assert!(observer.hello["fidelity"].get("microphone").is_none());
    assert_eq!(observer.microphone().unwrap_err().0, "unsupported");
    wait_for("the unavailable microphone guard", || {
        let tree = observer.tree().unwrap();
        tree.nodes
            .iter()
            .any(|n| n["id"] == "status" && n["label"] == "Unavailable")
            && tree
                .nodes
                .iter()
                .any(|n| n["id"] == "request" && n["disabled"] == true)
    });
    assert!(observer.permissions().unwrap().waiting.is_empty());
}

#[test]
#[ignore = "requires APPSIM_CLI and the Microphone fixture"]
fn a_microphone_observer_sees_revocation_and_only_completed_recordings() {
    use appsim::PermissionState::{Denied, Granted, Undetermined};
    use serde_json::Value;

    // The app checks its own recorder and output. The SDK reads no audio
    // or file locations and never touches a control if the guard failed.
    fn report(reader: &mut Control, status: &str, authorization: &str) -> Value {
        let mut result = None;
        wait_for(status, || {
            let tree = reader.tree().unwrap();
            let labelled = |key: &str, label: &str| {
                tree.nodes
                    .iter()
                    .any(|n| n["id"] == key && n["label"] == label)
            };
            assert!(
                !labelled("status", "Unavailable"),
                "fixture rejected the adapter"
            );
            if !labelled("status", status) || !labelled("authorization", authorization) {
                return false;
            }
            let metrics = tree.nodes.iter().find(|n| n["id"] == "metrics").unwrap();
            let data: Value = serde_json::from_str(metrics["value"].as_str().unwrap()).unwrap();
            if status == "Recording" && data["time_ms"].as_u64().unwrap() < 180 {
                return false;
            }
            result = Some(data);
            true
        });
        result.unwrap()
    }

    let phone = Phone::launch(
        "microphone",
        LaunchOptions {
            synthetic_microphone: Some(true),
            ..Default::default()
        },
    );
    let mut ui = phone.control();
    let reader = phone.owner.grant(&phone.target, "observer").unwrap();
    let mut observer = reader.connect(&phone.target).unwrap();
    assert_eq!(
        phone
            .owner
            .status(&phone.target)
            .unwrap()
            .synthetic_microphone,
        Some(true)
    );
    for control in [&ui, &observer] {
        assert_eq!(control.hello["offline"], true);
        assert_eq!(control.hello["synthetic_microphone"], true);
        assert_eq!(control.hello["fidelity"]["microphone"], "simulated");
    }
    let mut sequence = 0;
    let mut observe = |reader: &mut Control, recording: bool, completed: u64| {
        let state = reader.microphone().unwrap();
        assert!(state.sequence > sequence);
        sequence = state.sequence;
        assert_eq!((state.recording, state.completed), (recording, completed));
    };
    observe(&mut observer, false, 0);
    assert_eq!(report(&mut observer, "Idle", "Pending")["requests"], 0);
    let ticket = reader.reserve().unwrap();
    assert_eq!(
        observer
            .permission(&ticket, Permission::Microphone, Granted)
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(
        reader.operation(&ticket).unwrap().state,
        OperationState::Reserved
    );
    reader.cancel(&ticket).unwrap();
    assert_eq!(
        observer.permissions().unwrap().states["microphone"],
        Undetermined
    );

    let permission = |driver: &mut Control, value| {
        dispatched(driver.permission(&phone.ticket(), Permission::Microphone, value));
        assert_eq!(driver.permissions().unwrap().states["microphone"], value);
    };
    phone.press(&mut ui, "request");
    wait_for("the microphone prompt", || {
        observer.permissions().unwrap().waiting == ["microphone"]
    });
    permission(&mut ui, Granted);
    report(&mut observer, "Idle", "Granted");
    phone.press(&mut ui, "start");
    assert_eq!(
        report(&mut observer, "Recording", "Granted")["published"],
        false
    );
    observe(&mut observer, true, 0);
    permission(&mut ui, Denied);
    let interrupted = report(&mut observer, "Interrupted", "Pending");
    assert_eq!(interrupted["published"], false);
    assert_eq!(interrupted["saved"], 0);
    assert_eq!(interrupted["frames"], 0);
    observe(&mut observer, false, 0);

    // Restoring permission alone must not resume or complete an old recording.
    permission(&mut ui, Granted);
    observe(&mut observer, false, 0);
    phone.press(&mut ui, "request");
    report(&mut observer, "Idle", "Granted");
    phone.press(&mut ui, "start");
    let recording = report(&mut observer, "Recording", "Granted");
    assert_eq!(recording["recordings"], 2);
    assert_eq!(recording["published"], false);
    observe(&mut observer, true, 0);
    drop(observer);
    let mut resumed = reader.connect(&phone.target).unwrap();
    observe(&mut resumed, true, 0);
    phone.press(&mut ui, "stop");
    let saved = report(&mut resumed, "Saved", "Granted");
    assert_eq!(saved["valid"], true);
    assert_eq!(saved["published"], true);
    assert_eq!(saved["saved"], 1);
    assert!(saved["frames"].as_u64().unwrap() >= 2400);
    observe(&mut resumed, false, 1);
    observe(&mut ui, false, 1);
}

#[test]
#[ignore = "requires APPSIM_CLI and the Camera fixture"]
fn a_synthetic_scan_reaches_the_app_once_and_clearing_survives_receipt_replay() {
    let phone = Phone::launch(
        "camera",
        LaunchOptions {
            synthetic_camera: Some(true),
            ..Default::default()
        },
    );
    let mut ui = phone.control();
    // Both the opt-in handshake and the live camera report must agree before
    // touching any control that could request a camera.
    let initial = ui.camera().unwrap();
    assert!(initial.available && !initial.authorized && !initial.running);
    assert_eq!(initial.position, CameraPosition::None);
    assert_eq!(ui.console(0, 1).unwrap_err().0, "unsupported");
    phone.press(&mut ui, "request");
    wait_for("the app's permission request", || {
        ui.permissions().unwrap().waiting == ["camera"]
    });
    dispatched(ui.permission(
        &phone.ticket(),
        Permission::Camera,
        PermissionState::Granted,
    ));
    phone.press(&mut ui, "start");
    wait_for("a synthetic frame", || {
        let camera = ui.camera().unwrap();
        camera.running && camera.authorized && camera.frames > 0
    });
    assert_eq!(ui.camera().unwrap().position, CameraPosition::Back);
    phone.press(&mut ui, "scan");
    let ticket = phone.ticket();
    let payload = "sdk-sample";
    dispatched(ui.camera_source(&ticket, 2, Some(payload)));
    wait_for("the app's QR delegate", || {
        ui.tree()
            .unwrap()
            .nodes
            .iter()
            .any(|n| n["id"] == "qr" && n["label"] == "QR 1 · sdk-sample")
    });
    let mut observer = phone.observer();
    let scanned = observer.camera().unwrap();
    assert_eq!(
        (scanned.source, scanned.scans, scanned.qr_enabled),
        (2, 1, true)
    );
    let operation = phone.owner.operation(&ticket).unwrap();
    assert_eq!(operation.state, OperationState::Complete);
    assert!(!format!("{operation:?}").contains(payload));

    dispatched(ui.camera_source(&phone.ticket(), 1, None));
    assert!(matches!(
        ui.camera_source(&ticket, 2, Some(payload)).unwrap(),
        Submission::Prior(op) if op.state == OperationState::Complete
    ));
    let cleared = observer.camera().unwrap();
    assert_eq!(
        (cleared.source, cleared.scans, cleared.qr_enabled),
        (1, 1, false)
    );
}

#[test]
#[ignore = "requires APPSIM_CLI and the Console fixture"]
fn a_driver_resumes_the_same_redacted_console_page_after_reconnecting() {
    let phone = Phone::launch(
        "console",
        LaunchOptions {
            console_level: Some(ConsoleLevel::Fault),
            ..Default::default()
        },
    );
    let mut ui = phone.control();
    assert!(!ui.camera().unwrap().available);
    assert!(ui.console(0, 64).unwrap().entries.is_empty());
    assert_eq!(phone.observer().console(0, 1).unwrap_err().0, "denied");
    phone.press(&mut ui, "emit");
    wait_for("both output streams", || {
        ui.console(0, 64).unwrap().next == 5
    });
    let first = ui.console(0, 2).unwrap();
    assert!(first.partial && first.more);
    assert_eq!(first.level, ConsoleLevel::Fault);
    assert_eq!((first.oldest, first.next), (1, 2));
    drop(ui);

    let driver = phone.owner.grant(&phone.target, "driver").unwrap();
    let mut resumed = driver.connect(&phone.target).unwrap();
    let rest = resumed.console(first.next, 64).unwrap();
    assert!(!rest.more);
    assert_eq!((rest.next, rest.overwritten, rest.expired), (5, 0, 0));
    let all = resumed.console(0, 64).unwrap().entries;
    assert_eq!(first.entries, all[..2]);
    assert_eq!(rest.entries, all[2..]);
    assert!(
        all.iter()
            .all(|e| e.level == ConsoleLevel::Fault && !e.inferred)
    );
    assert_eq!(all.iter().filter(|e| e.truncated).count(), 1);
    // The two descriptors can drain in either order.
    for (source, event) in [
        (ConsoleSource::Stdout, ConsoleEvent::Action),
        (ConsoleSource::Stderr, ConsoleEvent::Failure),
    ] {
        assert!(all.iter().any(|e| e.source == source && e.event == event));
    }
    assert_eq!(
        all.iter()
            .filter(|e| e.event == ConsoleEvent::Redacted)
            .count(),
        3
    );
}

#[test]
#[ignore = "requires APPSIM_CLI and the Accessibility fixture"]
fn an_observer_resolves_a_group_while_the_driver_cancels_then_finishes_a_contact() {
    let phone = Phone::launch("accessibility", LaunchOptions::default());
    let mut ui = phone.control();
    let mut observer = phone.observer();
    let button = observer
        .wait_for_target("budget", Duration::from_secs(5))
        .unwrap();
    let geometry = &button.geometry;
    let direct = observer.hit_test(geometry, button.x, button.y).unwrap();
    assert!(matches!(direct.hit, Hit::Exact { .. }));
    assert_eq!(direct.node().unwrap()["id"], "budget");

    // Resolve the right half of the public row. The actual button below
    // that point is deliberately absent from both accessibility projections.
    let row = direct
        .tree
        .nodes
        .iter()
        .find(|n| n["id"] == "adjustable-row")
        .unwrap();
    let [left, top, width, height]: [f64; 4] =
        serde_json::from_value(row["frame"].clone()).unwrap();
    let (x, y) = (left + width * 0.75, top + height / 2.);
    let grouped = observer.hit_test_with_containers(geometry, x, y).unwrap();
    assert!(matches!(grouped.hit, Hit::Grouped { .. }));
    assert_eq!(grouped.node(), Some(row));
    assert!(grouped.sequence > direct.sequence);
    assert!(
        !serde_json::to_string(&grouped.tree.nodes)
            .unwrap()
            .contains("-canary")
    );
    assert_eq!(row["value"], "0");

    for (last, expected) in [(PointerPhase::Cancel, "0"), (PointerPhase::End, "1")] {
        let contact = pointer_id();
        let [begin, movement, finish] = std::array::from_fn(|_| phone.ticket());
        let send = |ui: &mut Control, ticket: &str, phase, at| {
            ui.pointer(ticket, geometry, &contact, phase, at, y)
        };
        dispatched(send(
            &mut ui,
            &begin,
            PointerPhase::Begin { tap_count: 1 },
            x,
        ));
        dispatched(send(&mut ui, &movement, PointerPhase::Move, x + 1.));
        let held = observer.hit_test(geometry, x, y).unwrap();
        assert_eq!(held.node().unwrap()["value"], "0");
        dispatched(send(&mut ui, &finish, last, x + 1.));
        drop(ui);
        ui = phone.control();
        assert!(matches!(
            send(&mut ui, &finish, last, x + 1.).unwrap(),
            Submission::Prior(op) if op.state == OperationState::Complete
        ));
        let result = observer.hit_test(geometry, x, y).unwrap();
        assert_eq!(result.node().unwrap()["value"], expected);
    }

    // Even an exact point loses its unique index when the virtual list
    // exhausts the traversal budget.
    dispatched(ui.tap(&phone.ticket(), geometry, button.x, button.y));
    let limited = observer.hit_test(geometry, button.x, button.y).unwrap();
    assert!(limited.tree.partial);
    assert_eq!(limited.hit, Hit::Partial);
    assert!(limited.node().is_none());
}

#[test]
#[ignore = "requires APPSIM_CLI and the Adjustable fixture"]
fn an_accessibility_adjustment_is_bound_to_the_observed_value_and_runs_once() {
    use appsim::{
        Adjustment::{Decrement, Increment},
        Tree,
    };

    fn quantity(reader: &mut Control, value: &str, calls: &str) -> (Tree, usize) {
        let mut snapshot = None;
        wait_for("a stable quantity and its callback count", || {
            let tree = reader.tree().unwrap();
            if tree.partial || tree.scrolling || tree.transitioning {
                return false;
            }
            let Some(index) = tree.nodes.iter().position(|n| {
                n["id"] == "quantity"
                    && n["role"] == "slider"
                    && n["label"] == "Quantity"
                    && n["value"] == value
                    && n["adjustment"].is_string()
            }) else {
                return false;
            };
            if !tree
                .nodes
                .iter()
                .any(|n| n["id"] == "calls" && n["label"] == calls)
            {
                return false;
            }
            assert!(
                tree.nodes
                    .iter()
                    .any(|n| n["id"] == "taps" && n["label"] == "0")
            );
            snapshot = Some((tree, index));
            true
        });
        snapshot.unwrap()
    }

    let phone = Phone::launch("adjustable", LaunchOptions::default());
    let mut observer = phone.observer();
    let mut ui = phone.control();
    assert_eq!(ui.hello["fidelity"]["adjust"], "simulated");
    let (initial, index) = quantity(&mut observer, "1", "0");
    let ticket = phone.ticket();
    assert_eq!(
        observer
            .adjust(&ticket, &initial, index, Increment)
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(
        phone.owner.operation(&ticket).unwrap().state,
        OperationState::Reserved
    );
    dispatched(ui.adjust(&ticket, &initial, index, Increment));
    let (increased, second) = quantity(&mut observer, "2", "1");
    let token = initial.nodes[index]["adjustment"].as_str().unwrap();
    assert!(increased.nodes[second]["adjustment"] != token);
    let receipt = phone.owner.operation(&ticket).unwrap();
    assert_eq!(receipt.state, OperationState::Complete);
    assert!(!format!("{receipt:?}").contains(token));
    drop(ui);

    // Replay uses the original immutable observation. It must return the
    // stored receipt even though the current value no longer matches.
    let mut resumed = phone.control();
    assert!(matches!(
        resumed.adjust(&ticket, &initial, index, Increment).unwrap(),
        Submission::Prior(op) if op.state == OperationState::Complete
    ));
    let [x, y, w, h]: [f64; 4] =
        serde_json::from_value(increased.nodes[second]["frame"].clone()).unwrap();
    dispatched(resumed.adjust_at(
        &phone.ticket(),
        &increased,
        second,
        x + w * 0.25,
        y + h / 2.,
        Decrement,
    ));
    let (before_change, third) = quantity(&mut observer, "1", "2");

    // The app changes only its value. Geometry alone cannot detect this.
    phone.press(&mut resumed, "change");
    let (changed, fourth) = quantity(&mut observer, "2", "2");
    assert_eq!(before_change.geometry.revision, changed.geometry.revision);
    assert!(before_change.nodes[third]["adjustment"] != changed.nodes[fourth]["adjustment"]);
    let stale = phone.ticket();
    assert_eq!(
        resumed
            .adjust(&stale, &before_change, third, Decrement)
            .unwrap_err()
            .0,
        "stale_target"
    );
    assert_eq!(
        phone.owner.operation(&stale).unwrap().state,
        OperationState::Rejected
    );
    dispatched(resumed.adjust(&phone.ticket(), &changed, fourth, Decrement));
    quantity(&mut observer, "1", "3");
}

#[test]
#[ignore = "requires APPSIM_CLI and the DisplayAccess fixture"]
fn a_contrast_receipt_survives_reconnection_without_reapplying_an_override() {
    use appsim::{DisplaySetting, SettingValue};

    let phone = Phone::launch("display-access", LaunchOptions::default());
    let mut observer = phone.observer();
    let contrast = |reader: &mut Control| {
        reader
            .look()
            .unwrap()
            .display_settings
            .expect("the app must report display settings")
            .increase_contrast
    };
    let initial = contrast(&mut observer);
    assert_eq!(initial.value, SettingValue::System);
    // Choose the opposite of the app's effective value. Either system
    // default is valid and only a simulated control may change the app.
    let (value, label) = if initial.enabled {
        (SettingValue::Off, "Off")
    } else {
        (SettingValue::On, "On")
    };
    let driver = phone.owner.grant(&phone.target, "driver").unwrap();
    let connect = || {
        let ui = driver.connect(&phone.target).unwrap();
        assert_eq!(ui.hello["fidelity"]["display_setting"], "simulated");
        ui
    };
    let mut ui = connect();
    let setting = DisplaySetting::IncreaseContrast;
    let ticket = driver.reserve().unwrap();
    dispatched(ui.set_display_setting(&ticket, setting, value));
    wait_for("the app and observer to agree on contrast", || {
        let current = contrast(&mut observer);
        current.value == value
            && current.enabled != initial.enabled
            && observer
                .tree()
                .unwrap()
                .nodes
                .iter()
                .any(|n| n["id"] == "increase_contrast" && n["label"] == label)
    });
    drop(ui);

    let mut resumed = connect();
    assert_eq!(contrast(&mut resumed).value, value);
    dispatched(resumed.set_display_setting(
        &driver.reserve().unwrap(),
        setting,
        SettingValue::System,
    ));
    assert!(matches!(
        resumed.set_display_setting(&ticket, setting, value).unwrap(),
        Submission::Prior(op)
            if op.state == OperationState::Complete && op.target().as_ref() == Some(&phone.target)
    ));
    assert_eq!(contrast(&mut observer).value, SettingValue::System);
}

#[test]
#[ignore = "requires APPSIM_CLI and the AccessibilityStatus fixture"]
fn a_simulated_voice_over_signal_changes_app_behavior_and_replay_is_inert() {
    use appsim::{AccessibilitySetting::VoiceOver, SettingValue};

    let phone = Phone::launch("accessibility-status", LaunchOptions::default());
    let viewer = phone.owner.grant(&phone.target, "observer").unwrap();
    let mut observer = viewer.connect(&phone.target).unwrap();
    let initial = observer.look().unwrap();
    assert_eq!(
        initial.accessibility_settings.unwrap().voice_over.value,
        SettingValue::System
    );
    let display = initial.display_settings.unwrap();
    let denied = viewer.reserve().unwrap();
    assert_eq!(
        observer
            .set_accessibility_setting(&denied, VoiceOver, SettingValue::On)
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(
        viewer.operation(&denied).unwrap().state,
        OperationState::Reserved
    );

    let driver = phone.owner.grant(&phone.target, "driver").unwrap();
    let connect = || {
        let ui = driver.connect(&phone.target).unwrap();
        assert_eq!(ui.hello["fidelity"]["accessibility_setting"], "simulated");
        ui
    };
    let set_voice = |ui: &mut Control, value| {
        let ticket = driver.reserve().unwrap();
        dispatched(ui.set_accessibility_setting(&ticket, VoiceOver, value));
    };
    let mut ui = connect();
    // Establish a known baseline independently of the host's preference.
    set_voice(&mut ui, SettingValue::Off);
    wait_for("the app to hide the VoiceOver action", || {
        let tree = observer.tree().unwrap();
        tree.nodes
            .iter()
            .any(|n| n["id"] == "voice_over" && n["label"] == "Off")
            && tree.nodes.iter().all(|n| n["id"] != "voice_action")
    });
    let enable = driver.reserve().unwrap();
    dispatched(ui.set_accessibility_setting(&enable, VoiceOver, SettingValue::On));
    wait_for(
        "the app to read the new signal inside its notification",
        || {
            observer
                .tree()
                .unwrap()
                .nodes
                .iter()
                .any(|n| n["id"] == "voice_over_changes" && n["value"] == "On")
        },
    );
    let current = observer.accessibility_settings().unwrap();
    assert_eq!(current.voice_over.value, SettingValue::On);
    assert!(current.voice_over.enabled);
    assert_eq!(observer.display_settings().unwrap(), display);
    let action = observer
        .wait_for_target("voice_action", Duration::from_secs(4))
        .unwrap();
    dispatched(ui.tap(
        &driver.reserve().unwrap(),
        &action.geometry,
        action.x,
        action.y,
    ));
    wait_for("one app action", || {
        observer
            .tree()
            .unwrap()
            .nodes
            .iter()
            .any(|n| n["id"] == "activations" && n["label"] == "1")
    });
    drop(ui);

    let mut resumed = connect();
    assert_eq!(resumed.accessibility_settings().unwrap(), current);
    set_voice(&mut resumed, SettingValue::Off);
    assert!(matches!(
        resumed.set_accessibility_setting(&enable, VoiceOver, SettingValue::On).unwrap(),
        Submission::Prior(op) if op.state == OperationState::Complete && op.target().as_ref() == Some(&phone.target)
    ));
    let restored = observer.accessibility_settings().unwrap().voice_over;
    assert_eq!(restored.value, SettingValue::Off);
    assert!(!restored.enabled);
    set_voice(&mut resumed, SettingValue::System);
    assert_eq!(
        observer.accessibility_settings().unwrap().voice_over.value,
        SettingValue::System
    );
}

#[test]
#[ignore = "requires APPSIM_CLI and the Fill fixture"]
fn only_a_driver_can_copy_cut_and_paste_whole_graphemes() {
    use appsim::EditKey::{Copy, Cut, MoveLeft, MoveRight, Paste, SelectLeft, SelectRight};
    use serde_json::{Value, json};

    // UIKit reports the selection as a UTF-16 range, even for a single
    // composed character. Read it independently of the editing channel.
    fn check(reader: &mut Control, text: &str, start: usize, length: usize, changes: u64) {
        wait_for("the editor's content, selection and change count", || {
            let tree = reader.tree().unwrap();
            let metrics = tree.nodes.iter().find(|n| n["id"] == "metrics").unwrap();
            let data: Value = serde_json::from_str(metrics["value"].as_str().unwrap()).unwrap();
            data["content"] == text
                && data["selection"] == json!([start, length])
                && data["changes"] == changes
        });
    }

    let phone = Phone::launch("fill", LaunchOptions::default());
    let mut ui = phone.control();
    let mut observer = phone.observer();
    phone.press(&mut ui, "partial");
    wait_for("the field to accept input", || {
        ui.look().unwrap().keyboard_up
    });
    let geometry = ui.look().unwrap().geometry;
    let emoji = "👩🏽‍💻";
    let accent = "e\u{301}";
    let text = format!("A{emoji}{accent}Z");
    let emoji_units = emoji.encode_utf16().count();
    let accent_units = accent.encode_utf16().count();
    dispatched(ui.fill(&phone.ticket(), &geometry, &text));
    dispatched(ui.set_clipboard(&phone.ticket(), "untouched"));
    dispatched(ui.key(&phone.ticket(), &geometry, MoveLeft));
    dispatched(ui.key(&phone.ticket(), &geometry, SelectLeft));
    check(&mut observer, &text, 1 + emoji_units, accent_units, 1);

    let copy = phone.ticket();
    assert_eq!(observer.can_drive().unwrap(), Some(false));
    assert_eq!(
        observer.key(&copy, &geometry, Copy).unwrap_err().0,
        "denied"
    );
    assert_eq!(
        phone.owner.operation(&copy).unwrap().state,
        OperationState::Reserved
    );
    assert_eq!(ui.clipboard().unwrap().text, "untouched");
    dispatched(ui.key(&copy, &geometry, Copy));
    assert_eq!(ui.clipboard().unwrap().text, accent);
    check(&mut observer, &text, 1 + emoji_units, accent_units, 1);

    // Collapse the selection, step over the entire emoji and select it
    // from the other side. Move it past the accent without splitting either.
    for key in [MoveLeft, MoveLeft, SelectRight] {
        dispatched(ui.key(&phone.ticket(), &geometry, key));
    }
    check(&mut observer, &text, 1, emoji_units, 1);
    dispatched(ui.key(&phone.ticket(), &geometry, Cut));
    check(&mut observer, &format!("A{accent}Z"), 1, 0, 2);
    assert_eq!(ui.clipboard().unwrap().text, emoji);
    dispatched(ui.key(&phone.ticket(), &geometry, MoveRight));
    let paste = phone.ticket();
    dispatched(ui.key(&paste, &geometry, Paste));
    let result = format!("A{accent}{emoji}Z");
    let caret = 1 + accent_units + emoji_units;
    check(&mut observer, &result, caret, 0, 3);
    drop(ui);

    let mut resumed = phone.control();
    for (ticket, key) in [(&copy, Copy), (&paste, Paste)] {
        assert!(matches!(
            resumed.key(ticket, &geometry, key).unwrap(),
            Submission::Prior(prior) if prior.state == OperationState::Complete
        ));
    }
    assert_eq!(resumed.clipboard().unwrap().text, emoji);
    check(&mut observer, &result, caret, 0, 3);
}

#[test]
#[ignore = "requires APPSIM_CLI and the Editing fixture"]
fn reconnecting_and_replaying_fill_or_clear_preserves_a_later_secure_edit() {
    let phone = Phone::launch("editing", LaunchOptions::default());
    let mut ui = phone.control();
    let mut observer = phone.observer();
    phone.press(&mut ui, "secret");
    wait_for("the secure field to accept input", || {
        ui.look().unwrap().keyboard_up
    });
    let geometry = ui.look().unwrap().geometry;
    let marker = "sdk-fill-canary";
    let replacement = format!("{marker}🌙");
    let mut check_length = |units: usize| {
        // The fixture's editing callback counts UTF-16 code units. Neither
        // the observer's tree nor operation receipts should echo the text.
        let expected = format!("private {units}");
        wait_for("the app's secure edit count", || {
            let tree = observer.tree().unwrap();
            assert!(!serde_json::to_string(&tree.nodes).unwrap().contains(marker));
            let field = tree.nodes.iter().find(|n| n["id"] == "secret").unwrap();
            assert_eq!(field["secure"], true);
            assert!(field.get("value").is_none());
            tree.nodes
                .iter()
                .any(|n| n["id"] == "echo" && n["label"] == expected)
        });
    };

    dispatched(ui.type_text(&phone.ticket(), &geometry, "abc"));
    check_length(3);
    let fill = phone.ticket();
    dispatched(ui.fill(&fill, &geometry, &replacement));
    check_length(replacement.encode_utf16().count());
    assert_eq!(ui.clear(&fill, &geometry).unwrap_err().0, "conflict");
    check_length(replacement.encode_utf16().count());
    let clear = phone.ticket();
    dispatched(ui.clear(&clear, &geometry));
    check_length(0);
    dispatched(ui.type_text(&phone.ticket(), &geometry, "xy"));
    check_length(2);
    drop(ui);

    let mut resumed = phone.control();
    // Clear is an empty fill. Either spelling with the same ticket must
    // recover the original receipt without deleting the newer input.
    for (ticket, text) in [(&fill, replacement.as_str()), (&clear, "")] {
        let receipt = phone.owner.operation(ticket).unwrap();
        assert_eq!(receipt.state, OperationState::Complete);
        assert!(!format!("{receipt:?}").contains(marker));
        let Submission::Prior(prior) = resumed.fill(ticket, &geometry, text).unwrap() else {
            panic!("an edit was dispatched twice");
        };
        assert_eq!(prior.state, OperationState::Complete);
        assert_eq!(prior.target().as_ref(), Some(&phone.target));
        assert!(!format!("{prior:?}").contains(marker));
        check_length(2);
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the Announcements fixture"]
fn announcement_readers_resume_independent_cursors_and_debug_omits_text() {
    let phone = Phone::launch(
        "announcements",
        LaunchOptions {
            capture_announcements: Some(true),
            ..Default::default()
        },
    );
    let status = phone.owner.status(&phone.target).unwrap();
    assert_eq!(status.capture_announcements, Some(true));
    let mut owner = phone.control();
    assert_eq!(owner.hello["capture_announcements"], true);
    let denied = phone.observer().announcements(0, 1).unwrap_err();
    assert_eq!(denied.0, "denied");
    let driver = phone.owner.grant(&phone.target, "driver").unwrap();
    let mut peer = driver.connect(&phone.target).unwrap();
    assert!(owner.announcements(0, 1).unwrap().entries.is_empty());

    phone.press(&mut owner, "burst");
    wait_for("three announcements", || {
        peer.announcements(0, 2).unwrap().more
    });
    let first = owner.announcements(0, 1).unwrap();
    let pair = peer.announcements(0, 2).unwrap();
    assert_eq!((first.next, pair.next), (1, 2));
    assert!(first.partial && pair.partial);
    assert!(first.more && pair.more);
    assert_eq!(first.entries, pair.entries[..1]);
    // Consecutive equal messages are separate events with different IDs.
    assert_eq!((pair.entries[0].id, pair.entries[1].id), (1, 2));
    assert!(pair.entries.iter().all(|e| e.text == "First pulse"));
    drop(owner);

    let mut resumed = phone.control();
    let tail = resumed.announcements(first.next, 2).unwrap();
    let last = peer.announcements(pair.next, 1).unwrap();
    assert!(tail.sequence > first.sequence && !tail.more && !last.more);
    assert_eq!((tail.oldest, tail.next, last.next), (1, 3, 3));
    assert_eq!((tail.overwritten, tail.expired), (0, 0));
    assert_eq!(tail.entries[0], pair.entries[1]);
    assert_eq!(last.entries, tail.entries[1..]);
    assert!(tail.entries[1].text == "Last pulse");
    assert!(tail.entries.iter().all(|e| !e.truncated));
    let empty = resumed.announcements(tail.next, 1).unwrap();
    assert!(empty.entries.is_empty() && !empty.more);
    assert_eq!(empty.next, tail.next);

    // Neither the page nor a single event should leak its text to Debug.
    for debug in [format!("{tail:?}"), format!("{:#?}", tail.entries[1])] {
        assert!(!debug.contains("First pulse") && !debug.contains("Last pulse"));
    }
}
