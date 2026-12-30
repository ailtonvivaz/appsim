//! Black-box SDK tests with separately built fixtures and a packaged engine.
use appsim::{
    AppState, Appearance, Client, Control, Dispatch, LaunchOptions, OperationState, Orientation,
    Permission, PermissionState, PhoneProfile, Status, Submission, Target, TextSize, Tree,
    credential,
};
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

#[path = "features/containers.rs"]
mod containers;
#[path = "features/launch_url.rs"]
mod launch_url;
#[path = "features/notification.rs"]
mod notification;
#[path = "features/observations.rs"]
mod observations;
#[path = "features/readiness.rs"]
mod readiness;
#[path = "owners/startup.rs"]
mod startup;
#[path = "features/target_wait.rs"]
mod target_wait;
#[path = "features/tools.rs"]
mod tools;

struct Run {
    owner: Client,
    target: Target,
    path: PathBuf,
    build: String,
    _home: tempfile::TempDir,
}

impl Run {
    fn start(bundle: &str, options: LaunchOptions) -> Self {
        let home = tempfile::tempdir().unwrap();
        let owner = Client::new(
            std::env::var_os("APPSIM_CLI").expect("supply a separately built engine"),
            credential(),
        )
        .with_root(home.path().join("state"));
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("build/fixtures")
            .join(bundle);
        let build = owner.inspect(&path).unwrap().build;
        let target = owner
            .launch_with_options(&path, &build, "sdk", &owner.reserve().unwrap(), options)
            .unwrap();
        Self {
            owner,
            target,
            path,
            build,
            _home: home,
        }
    }

    fn ticket(&self) -> String {
        self.owner.reserve().unwrap()
    }

    fn wait(&self, ready: bool) -> Status {
        if ready {
            return startup::wait(
                &self.owner,
                &self.target,
                |s| s.health == "interactive",
                || {},
            );
        }
        let until = Instant::now() + Duration::from_secs(15);
        loop {
            let status = self.owner.status(&self.target).unwrap();
            if status.stage == "exited" && status.cleanup == "complete" {
                return status;
            }
            assert!(Instant::now() < until, "{status:?}");
            thread::sleep(Duration::from_millis(50));
        }
    }

    fn restart(&mut self, options: LaunchOptions) -> Status {
        self.owner.stop(&self.target).unwrap();
        self.wait(false);
        self.target = self
            .owner
            .relaunch_with_options(
                &self.target,
                &self.path,
                &self.build,
                &self.ticket(),
                options,
            )
            .unwrap();
        self.wait(true)
    }
}

impl Drop for Run {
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

fn dispatched(reply: appsim::Result<Submission<Dispatch>>) {
    assert!(matches!(reply.unwrap(), Submission::New(d) if d.dispatched && d.sequence > 0));
}

fn center(tree: &Tree, id: &str) -> (f64, f64) {
    let frame = &tree.nodes.iter().find(|n| n["id"] == id).unwrap()["frame"];
    let mid = |i: usize| frame[i].as_f64().unwrap() + frame[i + 2].as_f64().unwrap() / 2.;
    (mid(0), mid(1))
}

fn await_label(ui: &mut Control, id: &str, label: &str) {
    let until = Instant::now() + Duration::from_secs(4);
    while !ui
        .tree()
        .unwrap()
        .nodes
        .iter()
        .any(|n| n["id"] == id && n["label"] == label)
    {
        assert!(Instant::now() < until, "expected change on {id}");
        thread::sleep(Duration::from_millis(40));
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the Swift UIKit fixture"]
fn orientation_is_generation_bound_and_observer_cannot_rotate() {
    let options = LaunchOptions {
        offline: Some(true),
        ..Default::default()
    };
    let run = Run::start("swift-uikit/Counter.app", options);
    run.wait(true);
    let inspection = run.owner.inspect(&run.path).unwrap();
    assert_eq!(inspection.orientations.unwrap(), ["portrait", "landscape"]);
    let mut ui = run.owner.connect(&run.target).unwrap();
    let viewer = run.owner.grant(&run.target, "observer").unwrap();
    let mut read = viewer.connect(&run.target).unwrap();
    assert_eq!(ui.can_drive().unwrap(), Some(true));
    assert_eq!(read.can_drive().unwrap(), Some(false));
    let reserved = viewer.reserve().unwrap();
    assert_eq!(
        read.rotate(&reserved, Orientation::Landscape)
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(
        viewer.operation(&reserved).unwrap().state,
        OperationState::Reserved
    );
    viewer.cancel(&reserved).unwrap();
    let mut geometry = read.surface().unwrap().geometry;
    for (axis, size) in [
        (Orientation::Landscape, [874., 402.]),
        (Orientation::Portrait, [402., 874.]),
    ] {
        assert_eq!(ui.supports_orientation(axis).unwrap(), Some(true));
        dispatched(ui.rotate(&run.ticket(), axis));
        let end = Instant::now() + Duration::from_secs(4);
        loop {
            let next = read.surface().unwrap().geometry;
            if [next.width, next.height] == size {
                assert!(next.revision > geometry.revision);
                geometry = next;
                break;
            }
            assert!(Instant::now() < end, "unchanged screen after rotation");
            thread::sleep(Duration::from_millis(40));
        }
    }
}

#[test]
#[ignore = "requires APPSIM_CLI and the Simulation fixture"]
fn scaled_phone_capture_simulation_and_generation_settings() {
    let options = LaunchOptions {
        profile: Some(PhoneProfile::Phone15Pro),
        offline: Some(true),
        ..Default::default()
    };
    let mut run = Run::start("simulation/Simulation.app", options);
    let status = run.wait(true);
    assert_eq!(status.profile.as_deref(), Some("iphone-15-pro"));
    assert_eq!(status.offline, Some(true));
    let mut ui = run.owner.connect(&run.target).unwrap();
    let screen = ui.look().unwrap();
    assert_eq!(screen.size, [393., 852.]);
    assert_eq!(screen.scale, 3.);
    assert_eq!(screen.machine, "iPhone16,1");
    assert_eq!(screen.idiom, 0);
    let surface = ui.surface().unwrap();
    assert_eq!(surface.geometry.revision, screen.geometry.revision);
    assert_eq!(surface.scale, screen.scale);
    let traits = surface.visual.unwrap();
    assert_eq!(traits.idiom, "phone");
    assert_eq!(traits.horizontal, "compact");
    assert_eq!(traits.vertical, "regular");
    assert!(matches!(traits.titlebar.as_str(), "hidden" | "absent"));
    assert_eq!(traits.safe_area.top, 59.);
    assert_eq!(traits.safe_area.bottom, 34.);
    for scale in 1..=3 {
        let capture = ui.capture_at_scale(scale).unwrap();
        assert_eq!(capture.scale, scale);
        assert_eq!(capture.geometry.revision, screen.geometry.revision);
        let image = png::Decoder::new(Cursor::new(&capture.png))
            .read_info()
            .unwrap();
        let factor = u32::from(scale);
        assert_eq!(
            (image.info().width, image.info().height),
            (393 * factor, 852 * factor)
        );
    }

    dispatched(ui.appearance(&run.ticket(), Appearance::Dark));
    dispatched(ui.text_size(&run.ticket(), TextSize::ExtraLarge));
    let end = Instant::now() + Duration::from_secs(4);
    loop {
        let look = ui.look().unwrap();
        if look.style == Appearance::Dark && look.text == "UICTContentSizeCategoryXL" {
            break;
        }
        assert!(Instant::now() < end, "trait change missing");
        thread::sleep(Duration::from_millis(40));
    }
    dispatched(ui.permission(
        &run.ticket(),
        Permission::Location,
        PermissionState::Granted,
    ));
    assert_eq!(
        ui.permissions().unwrap().states["location"],
        PermissionState::Granted
    );
    assert_eq!(
        ui.permissions().unwrap().location_services_enabled,
        Some(true)
    );
    let switch = run.ticket();
    dispatched(ui.location_services(&switch, false));
    assert!(matches!(
        ui.location_services(&switch, false),
        Ok(Submission::Prior(op)) if op.state == OperationState::Complete
    ));
    let disabled = ui.permissions().unwrap();
    assert_eq!(disabled.location_services_enabled, Some(false));
    assert_eq!(disabled.states["location"], PermissionState::Granted);
    assert_eq!(
        ui.location(&run.ticket(), 5., 10.).unwrap_err().0,
        "unsupported"
    );
    dispatched(ui.location_services(&run.ticket(), true));
    assert_eq!(
        ui.permissions().unwrap().location_services_enabled,
        Some(true)
    );
    dispatched(ui.location(&run.ticket(), 12.3456, -56.7891));
    dispatched(ui.set_clipboard(&run.ticket(), "client-🍊"));
    assert!(ui.clipboard().unwrap().text == "client-🍊");
    let link = "appsim-test://local/show";
    let ticket = run.ticket();
    dispatched(ui.open(&ticket, link));
    assert!(
        matches!(ui.open(&ticket,link), Ok(Submission::Prior(op)) if op.state == OperationState::Complete)
    );
    let tree = ui.tree().unwrap();
    let (x, y) = center(&tree, "read");
    dispatched(ui.tap(&run.ticket(), &tree.geometry, x, y));
    await_label(&mut ui, "board", "From client");
    await_label(&mut ui, "coordinates", "12.3456 -56.7891");
    await_label(&mut ui, "route", "Received 1");
    let lifecycle = ui.lifecycle().unwrap();
    assert_eq!(lifecycle.state, AppState::Foreground);
    assert!(lifecycle.simulated && !lifecycle.process_suspended);
    let ticket = run.ticket();
    dispatched(ui.app_state(&ticket, AppState::Background));
    assert_eq!(ui.lifecycle().unwrap().state, AppState::Background);
    let traffic = ui.traffic().unwrap();
    assert!(traffic.partial);
    assert_eq!(traffic.started, traffic.completed + traffic.in_flight);
    dispatched(ui.app_state(&run.ticket(), AppState::Foreground));
    // Repeating the previous ticket must not move the app back to the background.
    assert!(matches!(
        ui.app_state(&ticket,AppState::Background),
        Ok(Submission::Prior(op)) if op.state == OperationState::Complete
    ));
    assert_eq!(ui.lifecycle().unwrap().state, AppState::Foreground);
    drop(ui);

    let retained = run.restart(LaunchOptions::default());
    assert_eq!(retained.profile, status.profile);
    assert_eq!(retained.offline, Some(true));
    assert!(
        run.owner
            .connect(&run.target)
            .unwrap()
            .clipboard()
            .unwrap()
            .text
            .is_empty()
    );
    let changed = run.restart(LaunchOptions {
        profile: Some(PhoneProfile::Phone17Pro),
        offline: Some(false),
        ..Default::default()
    });
    assert_eq!(changed.profile.as_deref(), Some("iphone-17-pro"));
    assert_eq!(changed.offline, Some(false));
    assert_eq!(
        run.owner.connect(&run.target).unwrap().look().unwrap().size,
        [402., 874.]
    );
}

#[test]
#[ignore = "requires APPSIM_CLI and the Input fixture"]
fn gestures_and_unicode_input_survive_reconnect_without_replay() {
    let run = Run::start("input/Counter.app", LaunchOptions::default());
    let status = run.wait(true);
    assert_eq!(status.profile.as_deref(), Some("iphone-17-pro"));
    assert_eq!(status.offline, Some(false));
    let mut ui = run.owner.connect(&run.target).unwrap();
    let tree = ui.tree().unwrap();
    let (x, y) = center(&tree, "pad");
    let ticket = run.ticket();
    assert_eq!(
        ui.swipe(
            &ticket,
            &tree.geometry,
            (x, y),
            (tree.geometry.width, y),
            260
        )
        .unwrap_err()
        .0,
        "outside_surface"
    );
    assert_eq!(
        run.owner.operation(&ticket).unwrap().state,
        OperationState::Reserved
    );
    dispatched(ui.swipe(&ticket, &tree.geometry, (x - 95., y), (x + 95., y), 260));
    await_label(&mut ui, "motion", "swipes 1 holds 0");
    dispatched(ui.long_press(&run.ticket(), &tree.geometry, x, y, 600));
    await_label(&mut ui, "motion", "swipes 1 holds 1");
    let (x, y) = center(&tree, "plain");
    dispatched(ui.tap(&run.ticket(), &tree.geometry, x, y));
    let text = "Café 👩🏽‍💻";
    let ticket = run.ticket();
    dispatched(ui.type_text(&ticket, &tree.geometry, text));
    await_label(&mut ui, "mirror", text);
    drop(ui);
    let mut next = run.owner.connect(&run.target).unwrap();
    assert!(
        matches!(next.type_text(&ticket,&tree.geometry,text), Ok(Submission::Prior(op)) if op.state == OperationState::Complete)
    );
    dispatched(next.type_text(&run.ticket(), &tree.geometry, "\u{8}Z"));
    await_label(&mut next, "mirror", "Café Z");
    let selection = run.ticket();
    dispatched(next.key(&selection, &tree.geometry, appsim::EditKey::SelectAll));
    dispatched(next.type_text(&run.ticket(), &tree.geometry, "Replace!"));
    await_label(&mut next, "mirror", "Replace!");
    drop(next);
    let mut resumed = run.owner.connect(&run.target).unwrap();
    // Replaying the original selection must leave the caret after the
    // replacement text. Otherwise the following deletion erases all text.
    assert!(matches!(
        resumed.key(&selection, &tree.geometry, appsim::EditKey::SelectAll),
        Ok(Submission::Prior(op)) if op.state == OperationState::Complete
    ));
    dispatched(resumed.key(
        &run.ticket(),
        &tree.geometry,
        appsim::EditKey::DeleteBackward,
    ));
    await_label(&mut resumed, "mirror", "Replace");
}
