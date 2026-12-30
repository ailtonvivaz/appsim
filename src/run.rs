//! The interactive command is an ordinary SDK client. It owns one ephemeral
//! run and grants the viewer only generation-scoped control of that app.
use appsim::wire::{self, Error, Result};
use appsim::{
    Client, ClientError, LaunchOptions, Operation, OperationState, Status, Submission, Target,
    credential,
};
use serde_json::json;
use std::ffi::OsString;
use std::io::{self, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::thread;
use std::time::{Duration, Instant};

const USAGE: &str = "appsim run <app-dir> [--viewer <absolute-path> | --no-viewer] [--name <name>]
           [--duration <seconds>] [--profile <id>] [--language en-US|pt-BR]
           [--console-level debug|info|warning|error|fault] [--capture-announcements] [--app-rate 0|30..60]
           [--offline [--allow-loopback <port>]] [--synthetic-camera] [--synthetic-microphone]
            [--synthetic-biometrics] [--simulated-clock] [--synthetic-motion]
            [--synthetic-bluetooth] [--synthetic-notifications] [--sample-libraries]
            [--diagnostics] [--capture-audio] [--inspect-data] [--capture-network]
            [--loopback-proxy | --metro-port <port>]

Launch a trusted arm64 iOS Simulator app in a temporary instance.
The app runs on Mac Catalyst with simulated display traits.
Profiles include iphone-17-pro (default), iphone-15-pro, iphone-compact,
iphone-large and ipad-11.
Network access is enabled unless --offline is set.
With --offline, --allow-loopback permits TCP connections to 127.0.0.1
and ::1 on one port (1 to 65535).
--capture-network enables private HTTP details. --loopback-proxy requires --allow-loopback.
--metro-port requires the same port and excludes --loopback-proxy.
--synthetic-camera enables simulated camera input.
--synthetic-microphone enables simulated microphone input.
Use --console-level for redacted, in-memory stdout and stderr events.
Use --capture-announcements to keep accessibility announcements in memory for this run.
The duration starts when the UI becomes interactive. Close the viewer or
press Ctrl+C to stop and dispose of the instance. Use --no-viewer for CI.";
const INVALID: Error = Error("invalid_request");
const BLOCKED: Error = Error("cleanup_blocked");
const RETRY_BUDGET: Duration = Duration::from_secs(2);
const RETRY_DELAY: Duration = Duration::from_millis(75);
static INTERRUPT: AtomicI32 = AtomicI32::new(0);

extern "C" fn interrupt(signal: i32) {
    let _ = INTERRUPT.compare_exchange(0, signal, Ordering::Relaxed, Ordering::Relaxed);
}

fn interrupted() -> Option<u8> {
    let signal = INTERRUPT.load(Ordering::Relaxed);
    (signal != 0).then_some(128 + signal as u8)
}

fn signals() -> Result<()> {
    for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
        // The handler only raises a flag. All shutdown work runs on the
        // main thread. This process exits immediately after the command.
        let handler = interrupt as *const () as libc::sighandler_t;
        if unsafe { libc::signal(signal, handler) } == libc::SIG_ERR {
            return Err(Error("io_failed"));
        }
    }
    Ok(())
}

#[derive(Default)]
struct Options {
    app: PathBuf,
    name: Option<String>,
    viewer: Option<PathBuf>,
    headless: bool,
    duration: Option<Duration>,
    launch: LaunchOptions,
}

fn identifier(value: OsString) -> Result<String> {
    let text = value.into_string().map_err(|_| INVALID)?;
    if text.is_empty()
        || text.starts_with('-')
        || text.len() > 64
        || !text
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
    {
        return Err(INVALID);
    }
    Ok(text)
}

fn positive(value: OsString) -> Result<u64> {
    value
        .to_str()
        .filter(|s| s.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|s| s.parse().ok())
        .filter(|&n| n > 0)
        .ok_or(INVALID)
}

impl Options {
    fn parse(mut args: impl Iterator<Item = OsString>) -> Result<Self> {
        let mut options = Self::default();
        while let Some(arg) = args.next() {
            let mut value = || args.next().ok_or(INVALID);
            match arg.to_str().ok_or(INVALID)? {
                "--viewer" if !options.headless && options.viewer.is_none() => {
                    let path = PathBuf::from(value()?);
                    if !path.is_absolute() {
                        return Err(INVALID);
                    }
                    options.viewer = Some(path);
                }
                "--no-viewer" if !options.headless && options.viewer.is_none() => {
                    options.headless = true
                }
                "--offline" if options.launch.offline.is_none() => {
                    options.launch.offline = Some(true)
                }
                "--synthetic-camera" if options.launch.synthetic_camera.is_none() => {
                    options.launch.synthetic_camera = Some(true)
                }
                "--synthetic-microphone" if options.launch.synthetic_microphone.is_none() => {
                    options.launch.synthetic_microphone = Some(true)
                }
                "--console-level" if options.launch.console_level.is_none() => {
                    options.launch.console_level = Some(identifier(value()?)?.parse().map_err(sdk)?)
                }
                "--app-rate" if options.launch.app_rate.is_none() => {
                    let fps = identifier(value()?)?.parse::<u8>().map_err(|_| INVALID)?;
                    options.launch.app_rate = Some(wire::app_rate(&json!(fps))?);
                }
                "--capture-announcements" if options.launch.capture_announcements.is_none() => {
                    options.launch.capture_announcements = Some(true)
                }
                "--synthetic-biometrics" if !options.launch.tools.synthetic_biometrics => {
                    options.launch.tools.synthetic_biometrics = true;
                }
                "--simulated-clock" if !options.launch.tools.simulated_clock => {
                    options.launch.tools.simulated_clock = true;
                }
                "--synthetic-motion" if !options.launch.tools.synthetic_motion => {
                    options.launch.tools.synthetic_motion = true;
                }
                "--synthetic-bluetooth" if !options.launch.tools.synthetic_bluetooth => {
                    options.launch.tools.synthetic_bluetooth = true;
                }
                "--synthetic-notifications" if !options.launch.tools.synthetic_notifications => {
                    options.launch.tools.synthetic_notifications = true;
                }
                "--sample-libraries" if !options.launch.tools.sample_libraries => {
                    options.launch.tools.sample_libraries = true;
                }
                "--diagnostics" if !options.launch.tools.diagnostics => {
                    options.launch.tools.diagnostics = true;
                }
                "--capture-network" if !options.launch.tools.capture_network => {
                    options.launch.tools.capture_network = true;
                }
                "--capture-audio" if !options.launch.tools.capture_audio => {
                    options.launch.tools.capture_audio = true;
                }
                "--metro-port" if options.launch.tools.metro_port.is_none() => {
                    options.launch.tools.metro_port =
                        Some(u16::try_from(positive(value()?)?).map_err(|_| INVALID)?);
                }
                "--loopback-proxy" if !options.launch.tools.loopback_proxy => {
                    options.launch.tools.loopback_proxy = true;
                }
                "--inspect-data" if !options.launch.tools.inspect_data => {
                    options.launch.tools.inspect_data = true;
                }
                "--allow-loopback" if options.launch.loopback_port.is_none() => {
                    let port = u16::try_from(positive(value()?)?).map_err(|_| INVALID)?;
                    options.launch.loopback_port = Some(port);
                }
                "--profile" if options.launch.profile.is_none() => {
                    options.launch.profile = Some(identifier(value()?)?.parse().map_err(sdk)?)
                }
                "--language" if options.launch.language.is_none() => {
                    options.launch.language = Some(identifier(value()?)?.parse().map_err(sdk)?)
                }
                "--name" if options.name.is_none() => options.name = Some(identifier(value()?)?),
                "--duration" if options.duration.is_none() => {
                    options.duration = Some(Duration::from_secs(positive(value()?)?));
                }
                path if !path.starts_with('-') && options.app.as_os_str().is_empty() => {
                    options.app = PathBuf::from(path);
                }
                _ => return Err(INVALID),
            }
        }
        options.launch.tools.validate(
            options.launch.offline == Some(true),
            options.launch.loopback_port,
        )?;
        if options.app.as_os_str().is_empty()
            || options.launch.loopback_port.is_some() && options.launch.offline != Some(true)
        {
            return Err(INVALID);
        }
        Ok(options)
    }

    fn locate_viewer(&self, engine: &Path) -> Result<Option<PathBuf>> {
        if self.headless {
            return Ok(None);
        }
        let bin = engine.parent().ok_or(INVALID)?;
        // Resolve from the trusted executable, never PATH or the app's cwd.
        let mut viewer = self
            .viewer
            .clone()
            .unwrap_or_else(|| bin.join("appsim-viewer"));
        if self.viewer.is_none()
            && !viewer.exists()
            && let Some(target) = bin.parent().filter(|p| p.ends_with("target"))
            && let Some(project) = target.parent()
        {
            viewer = project.join("build/viewer/appsim-viewer");
        }
        let missing = Error("viewer_unavailable");
        let meta = viewer.metadata().map_err(|_| missing)?;
        if !meta.is_file() || meta.permissions().mode() & 0o111 == 0 {
            return Err(missing);
        }
        Ok(Some(viewer))
    }
}

#[test]
fn tools_require_single_use_flags_and_consistent_network_selection() {
    let parse = |args: &[&str]| Options::parse(args.iter().copied().map(OsString::from));
    for key in appsim::ToolOptions::KEYS {
        let flag = format!("--{}", key.replace('_', "-"));
        assert_eq!(
            parse(&["Sample.app", &flag]).is_err(),
            matches!(*key, "metro_port" | "loopback_proxy")
        );
        if *key == "metro_port" {
            assert!(
                parse(&[
                    "Sample.app",
                    "--offline",
                    "--allow-loopback",
                    "1234",
                    &flag,
                    "1234"
                ])
                .is_ok()
            );
            assert!(
                parse(&[
                    "Sample.app",
                    "--offline",
                    "--allow-loopback",
                    "1234",
                    &flag,
                    "1235"
                ])
                .is_err()
            );
        } else {
            let mut args = vec!["Sample.app", "--offline", "--allow-loopback", "8081", &flag];
            let tools = parse(&args).unwrap().launch.tools;
            assert_eq!(json!(tools)[*key], true);
            args.push(&flag);
            assert!(parse(&args).is_err());
        }
    }
    assert!(
        parse(&[
            "Sample.app",
            "--offline",
            "--allow-loopback",
            "1234",
            "--metro-port",
            "1234",
            "--loopback-proxy"
        ])
        .is_err()
    );
}

#[test]
fn announcements_are_an_explicit_flag_without_a_value() {
    let parse = |args: &[&str]| Options::parse(args.iter().copied().map(OsString::from));
    let flag = "--capture-announcements";
    assert_eq!(
        parse(&["Sample.app"]).unwrap().launch.capture_announcements,
        None
    );
    for args in [["Sample.app", flag], [flag, "Sample.app"]] {
        assert_eq!(
            parse(&args).unwrap().launch.capture_announcements,
            Some(true)
        );
    }
    assert!(parse(&["Sample.app", flag, flag]).is_err());
    assert!(parse(&["Sample.app", flag, "false"]).is_err());
    assert!(parse(&["Sample.app", "--capture-announcements=true"]).is_err());
}

#[test]
fn console_level_requires_one_explicit_known_value() {
    let parse = |args: &[&str]| Options::parse(args.iter().copied().map(OsString::from));
    assert_eq!(parse(&["Sample.app"]).unwrap().launch.console_level, None);
    for level in ["debug", "info", "warning", "error", "fault"] {
        let launch = parse(&["--console-level", level, "Sample.app"])
            .unwrap()
            .launch;
        assert_eq!(launch.console_level.unwrap().as_str(), level);
    }
    assert!(parse(&["Sample.app", "--console-level"]).is_err());
    assert!(parse(&["Sample.app", "--console-level", "INFO"]).is_err());
    assert!(
        parse(&[
            "Sample.app",
            "--console-level",
            "debug",
            "--console-level",
            "info"
        ])
        .is_err()
    );
}

#[test]
fn synthetic_microphone_is_independent_of_network_and_camera() {
    let parse = |args: &[&str]| Options::parse(args.iter().copied().map(OsString::from));
    let mic = "--synthetic-microphone";
    assert_eq!(
        parse(&["Sample.app"]).unwrap().launch.synthetic_microphone,
        None
    );
    assert!(parse(&["Sample.app", mic]).is_ok());
    assert!(parse(&["Sample.app", "--offline", mic, mic]).is_err());
    let only = parse(&[mic, "Sample.app", "--offline"]).unwrap().launch;
    assert_eq!(only.synthetic_microphone, Some(true));
    assert_eq!(only.synthetic_camera, None);
    let both = parse(&["Sample.app", "--offline", "--synthetic-camera", mic])
        .unwrap()
        .launch;
    assert_eq!(both.synthetic_microphone, Some(true));
    assert_eq!(both.synthetic_camera, Some(true));
}

#[test]
fn synthetic_camera_accepts_either_network_mode() {
    let parse = |args: &[&str]| Options::parse(args.iter().copied().map(OsString::from));
    assert_eq!(
        parse(&["Sample.app"]).unwrap().launch.synthetic_camera,
        None
    );
    for args in [
        ["Sample.app", "--offline", "--synthetic-camera"],
        ["--synthetic-camera", "--offline", "Sample.app"],
    ] {
        let options = parse(&args).unwrap().launch;
        assert_eq!(options.offline, Some(true));
        assert_eq!(options.synthetic_camera, Some(true));
    }
    assert!(parse(&["Sample.app", "--synthetic-camera"]).is_ok());
    assert!(
        parse(&[
            "Sample.app",
            "--offline",
            "--synthetic-camera",
            "--synthetic-camera"
        ])
        .is_err()
    );
}

fn sdk(error: ClientError) -> Error {
    match error.0.as_str() {
        "invalid_build" => Error("invalid_build"),
        "build_changed" => Error("build_changed"),
        "invalid_response" => Error("invalid_response"),
        "engine_unavailable" => Error("engine_unavailable"),
        code => Error::from_peer(code),
    }
}

// Live operations yield to signals. Recovery still needs the original
// credential and ticket after a signal and uses a fixed cleanup deadline.
struct Retry {
    until: Instant,
    interruptible: bool,
}

impl Retry {
    fn live() -> Self {
        Self {
            until: Instant::now() + RETRY_BUDGET,
            interruptible: true,
        }
    }

    fn recovery(until: Instant) -> Self {
        Self {
            until,
            interruptible: false,
        }
    }

    fn check(&self) -> Result<()> {
        if self.interruptible && interrupted().is_some() {
            return Err(Error("canceled"));
        }
        if Instant::now() >= self.until {
            return Err(if self.interruptible {
                Error("busy")
            } else {
                BLOCKED
            });
        }
        Ok(())
    }

    // Only reads, unissued reservations and idempotent cancellation are
    // safe here. Never wrap launch, renewal or disposal in this loop.
    fn busy<T>(&self, mut request: impl FnMut() -> appsim::Result<T>) -> Result<T> {
        loop {
            self.check()?;
            match request() {
                Err(error) if error.0 == "busy" => {
                    thread::sleep(
                        RETRY_DELAY.min(self.until.saturating_duration_since(Instant::now())),
                    );
                }
                result => return result.map_err(sdk),
            }
        }
    }

    // If the request races admission, the cancellation result decides
    // whether the ticket can still dispatch. A read alone cannot prove that.
    fn receipt(&self, client: &Client, ticket: &str) -> Result<Operation> {
        let op = self.busy(|| client.operation(ticket))?;
        if matches!(op.state, OperationState::Reserved | OperationState::Queued) {
            self.busy(|| client.cancel(ticket))
        } else {
            Ok(op)
        }
    }
}

fn canceled(op: &Operation, target: &Target) -> bool {
    op.state == OperationState::Canceled
        && ((op.instance.is_none() && op.generation.is_none())
            || op.target().as_ref() == Some(target))
}

// Only a definitive pre-intent outcome permits another disposal ticket.
// A busy transport response alone says nothing about a committed removal.
fn disposal_not_started(op: &Operation, target: &Target) -> bool {
    canceled(op, target)
        || (op.state == OperationState::Rejected
            && op.target().as_ref() == Some(target)
            && op.result.as_ref() == Some(&json!({"error":"busy"})))
}

#[test]
fn a_busy_disposal_requires_a_definitive_rejection_for_this_generation() {
    let target = Target {
        instance: "1".repeat(32),
        generation: "2".repeat(32),
    };
    let mut op = Operation {
        state: OperationState::Rejected,
        instance: Some(target.instance.clone()),
        generation: Some(target.generation.clone()),
        result: Some(json!({"error":"busy"})),
    };
    assert!(disposal_not_started(&op, &target));
    for state in [
        OperationState::Queued,
        OperationState::Dispatching,
        OperationState::Complete,
        OperationState::Unknown,
    ] {
        op.state = state;
        assert!(!disposal_not_started(&op, &target));
    }
    op.state = OperationState::Rejected;
    op.generation = Some("3".repeat(32));
    assert!(!disposal_not_started(&op, &target));
    op.generation = Some(target.generation.clone());
    op.result = Some(json!({"error":"outcome_unknown"}));
    assert!(!disposal_not_started(&op, &target));
}

fn launch(client: &Client, options: &Options, build: &str) -> Result<Target> {
    let ticket = Retry::live().busy(|| client.reserve())?;
    if interrupted().is_some() {
        let _ = client.cancel(&ticket);
        return Err(Error("canceled"));
    }
    let name = options
        .name
        .clone()
        .unwrap_or_else(|| format!("run-{}", &credential()[..12]));
    match client
        .launch_with_options(&options.app, build, &name, &ticket, options.launch)
        .map_err(sdk)
    {
        Ok(target) => Ok(target),
        Err(error) => {
            // A closed reply pipe can hide a committed launch. Cancel an
            // unused reservation or recover its target. Never send launch twice.
            let operation = Retry::recovery(Instant::now() + RETRY_BUDGET)
                .receipt(client, &ticket)
                .map_err(|_| error)?;
            operation.target().ok_or(error)
        }
    }
}

struct Viewer(Child);

impl Viewer {
    fn start(
        path: &Path,
        engine: &Path,
        client: &Client,
        target: &Target,
        build: &str,
    ) -> Result<Self> {
        let grant = Retry::live()
            .busy(|| client.manage(Some(target), "grant", "", json!({"role":"driver"})))?;
        let auth = grant["auth"]
            .as_str()
            .filter(|s| wire::is_hex(s, 64))
            .ok_or(Error("invalid_response"))?;
        let mut viewer = Self(
            Command::new(path)
                .arg(engine)
                .process_group(0)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|_| Error("viewer_unavailable"))?,
        );
        let mut bootstrap = viewer.0.stdin.take().ok_or(Error("disconnected"))?;
        wire::write(
            &mut bootstrap,
            &json!({
                "auth":auth,"instance":target.instance,"generation":target.generation,"build":build
            }),
        )?;
        Ok(viewer)
    }

    fn closed(&mut self) -> Result<bool> {
        match self.0.try_wait()? {
            None => Ok(false),
            Some(status) if status.success() => Ok(true),
            Some(status) if status.code() == Some(4) => Err(Error("disconnected")),
            Some(_) => Err(Error("viewer_failed")),
        }
    }
}

impl Drop for Viewer {
    fn drop(&mut self) {
        if !matches!(self.0.try_wait(), Ok(None)) {
            return;
        }
        // The viewer is our own unreaped direct child. The SDK handles all
        // app process management. A broken viewer cannot delay stop forever.
        unsafe {
            libc::kill(self.0.id() as i32, libc::SIGTERM);
        }
        let end = Instant::now() + Duration::from_secs(2);
        while Instant::now() < end {
            if !matches!(self.0.try_wait(), Ok(None)) {
                return;
            }
            thread::sleep(Duration::from_millis(25));
        }
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn renew(client: &Client, target: &Target) -> Result<()> {
    let retry = Retry::live();
    loop {
        let ticket = retry.busy(|| client.reserve())?;
        retry.check()?;
        let op = match client.renew(target, &ticket) {
            Ok(Submission::New(_)) => return Ok(()),
            Ok(Submission::Prior(op)) => op,
            Err(error) if matches!(error.0.as_str(), "busy" | "outcome_unknown") => {
                retry.receipt(client, &ticket)?
            }
            Err(error) => return Err(sdk(error)),
        };
        if op.state == OperationState::Complete && op.target().as_ref() == Some(target) {
            return Ok(());
        }
        if !canceled(&op, target) {
            return Err(Error("outcome_unknown"));
        }
        thread::sleep(RETRY_DELAY);
    }
}

fn report_exit(status: &Status) {
    let _ = writeln!(
        io::stderr(),
        "appsim run ended (stage={}, reason={}, exit_kind={})",
        status.last_stage.as_deref().unwrap_or(&status.stage),
        status.reason.as_deref().unwrap_or("unknown"),
        status.exit_kind.as_deref().unwrap_or("unknown")
    );
}

fn drive(
    client: &Client,
    target: &Target,
    build: &str,
    engine: &Path,
    viewer_path: Option<&Path>,
    duration: Option<Duration>,
) -> Result<()> {
    let start = Instant::now();
    let mut ready = None;
    let mut next_renewal = start + Duration::from_secs(8);
    let mut next_check = start;
    let mut viewer: Option<Viewer> = None;
    loop {
        let now = Instant::now();
        if interrupted().is_some() {
            return Ok(());
        }
        if let Some(ui) = &mut viewer
            && ui.closed()?
        {
            return Ok(());
        }
        if now >= next_check {
            let status = Retry::live().busy(|| client.status(target))?;
            if status.build != build {
                return Err(Error("build_changed"));
            }
            if status.stage == "exited" || status.reconcile_required || status.cleanup == "blocked"
            {
                report_exit(&status);
                if ready.is_some() && status.exit_kind.as_deref() == Some("normal") {
                    return Ok(());
                }
                return Err(Error("app_exited"));
            }
            if ready.is_none() && status.stage == "running" && status.health == "interactive" {
                let control = Retry::live().busy(|| client.connect(target))?;
                if control.hello["build"] != build {
                    return Err(Error("build_changed"));
                }
                drop(control);
                if let Some(path) = viewer_path {
                    viewer = Some(Viewer::start(path, engine, client, target, build)?);
                }
                ready = Some(Instant::now());
                let _ = writeln!(io::stderr(), "appsim ready. Press Ctrl+C to stop.");
            }
            if ready.is_none() && start.elapsed() >= Duration::from_secs(126) {
                report_exit(&status);
                return Err(Error("deadline"));
            }
            next_check = now + Duration::from_millis(if ready.is_some() { 750 } else { 120 });
        }
        if let (Some(ready), Some(limit)) = (ready, duration)
            && ready.elapsed() >= limit
        {
            return Ok(());
        }
        if now >= next_renewal {
            renew(client, target)?;
            next_renewal = now + Duration::from_secs(8);
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn shutdown(client: &Client, target: &Target) -> Result<()> {
    let limit = Instant::now() + Duration::from_secs(12);
    let retry = Retry::recovery(limit);
    let mut requested = false;
    let mut may_dispose = true;
    while Instant::now() < limit {
        if !requested {
            // Stop may observe a launch holding its lock before the
            // supervisor registers. That snapshot is not an acknowledgement.
            requested = client
                .stop(target)
                .is_ok_and(|reply| reply["accepted"] == true || reply["stage"] == "exited");
        }
        match client.reconcile(target) {
            Ok(status)
                if !status.held
                    && !status.reconcile_required
                    && status.stage == "exited"
                    && status.cleanup == "complete" =>
            {
                if status.storage == "disposed" {
                    return Ok(());
                }
                if status.storage == "retained" && may_dispose {
                    let disposer = retry.busy(|| client.grant(target, "dispose"))?;
                    let ticket = retry.busy(|| disposer.reserve())?;
                    retry.check()?;
                    // Even a proven rejection must go through a fresh,
                    // unheld reconciliation on the next iteration. Only
                    // reconciliation can finish a stored or uncertain intent.
                    may_dispose = match disposer.dispose(target, &ticket).map_err(sdk) {
                        Ok(Submission::New(_)) => false,
                        Ok(Submission::Prior(op)) => disposal_not_started(&op, target),
                        Err(Error("busy" | "outcome_unknown")) => {
                            let op = retry.receipt(&disposer, &ticket)?;
                            disposal_not_started(&op, target)
                        }
                        Err(error) => return Err(error),
                    };
                }
            }
            Ok(_) => {}
            Err(error)
                if matches!(
                    error.0.as_str(),
                    "busy" | "cleanup_blocked" | "disconnected" | "deadline"
                ) => {}
            Err(error) => return Err(sdk(error)),
        }
        thread::sleep(RETRY_DELAY);
    }
    Err(BLOCKED)
}

fn execute(options: Options) -> Result<()> {
    signals()?;
    let engine = std::env::current_exe()?;
    let viewer = options.locate_viewer(&engine)?;
    let client = Client::new(&engine, credential());
    let input = match options.launch.profile {
        Some(profile) => client.inspect_profile(&options.app, profile),
        None => client.inspect(&options.app),
    }
    .map_err(sdk)?;
    if interrupted().is_some() {
        return Ok(());
    }
    let _ = writeln!(io::stderr(), "Preparing a temporary app instance.");
    let target = launch(&client, &options, &input.build)?;
    let result = drive(
        &client,
        &target,
        &input.build,
        &engine,
        viewer.as_deref(),
        options.duration,
    );
    if let Err(error) = shutdown(&client, &target) {
        let _ = writeln!(
            io::stderr(),
            "Cleanup could not be confirmed. Retained state requires recovery."
        );
        return Err(error);
    }
    let _ = writeln!(io::stderr(), "Temporary app instance stopped and disposed.");
    if interrupted().is_some() {
        Ok(())
    } else {
        result
    }
}

pub fn run(args: impl Iterator<Item = OsString>) -> Result<u8> {
    let mut args = args.peekable();
    if args
        .peek()
        .is_some_and(|arg| arg == "--help" || arg == "-h")
    {
        let _ = writeln!(io::stdout(), "{USAGE}");
        return Ok(0);
    }
    let result = Options::parse(args).and_then(execute);
    if let Err(error) = result {
        if error.0 == "canceled"
            && let Some(code) = interrupted()
        {
            return Ok(code);
        }
        let _ = writeln!(io::stderr(), "appsim run failed ({})", error.0);
        match error.0 {
            "invalid_request" => {
                let _ = writeln!(io::stderr(), "{USAGE}");
            }
            "viewer_unavailable" => {
                let _ = writeln!(
                    io::stderr(),
                    "Use --viewer with a trusted absolute executable path, or --no-viewer."
                );
            }
            _ => {}
        }
        return Ok(error.status());
    }
    Ok(interrupted().unwrap_or(0))
}
