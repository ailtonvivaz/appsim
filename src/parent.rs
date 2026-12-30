//! The only process that waits for or signals a running app in normal operation.
//! Its control channel is private and has exactly one writer, the supervisor.
use crate::host::{self, Identity};
use crate::orientation::Orientations;
use crate::registry::{self, Instance, Registry};
use appsim::wire::{self, Error, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fs::File;
use std::io::{BufReader, Write};
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::Duration;

mod exit_observer;
mod signing;
use exit_observer::ExitObserver;

const TICK: Duration = Duration::from_millis(25);
const SILENCE: u64 = 5_000;
const GRACE: u64 = 3_000;
const PULSE_MS: u64 = 1_000;

// A sleeping host spends the lease but cannot send heartbeats. Sample both
// clocks before accepting any order, including a renewal already in the pipe.
fn expired(expires: u64, last_beat: u64, continuous: u64, awake: u64) -> bool {
    continuous >= expires || awake.saturating_sub(last_beat) >= SILENCE
}

// Use the supervisor's sample even if this process was paused with a
// complete order in its inbox. Receipt time cannot prove liveness.
fn pulse_deadline(previous: u64, sent: u64, received: u64) -> Result<u64> {
    if sent < previous || sent > received || received - sent >= SILENCE {
        return Err(Error("parent_lost"));
    }
    sent.checked_add(SILENCE).ok_or(Error("parent_lost"))
}

// A renewal changes only the owner clock. In particular a buffered renewal
// must neither revive an expired owner nor create a new supervisor heartbeat.
fn renewal_deadline(
    expires: u64,
    renewed: u64,
    continuous: u64,
    last_beat: u64,
    awake: u64,
) -> Result<u64> {
    if continuous >= expires || renewed < expires || renewed - continuous > registry::LEASE_MS {
        return Err(Error("expired"));
    }
    pulse_deadline(last_beat, last_beat, awake)
}

#[cfg(test)]
mod clock_tests {
    use super::*;

    #[test]
    fn buffered_heartbeat_keeps_its_original_deadline() {
        assert_eq!(pulse_deadline(500, 1000, 5999).unwrap(), 6000);
        assert!(pulse_deadline(500, 1000, 6000).is_err());
        assert!(pulse_deadline(1001, 1000, 1100).is_err());
        assert!(pulse_deadline(500, 1000, 999).is_err());
        assert!(pulse_deadline(500, u64::MAX, u64::MAX).is_err());
    }

    #[test]
    fn renewing_the_owner_cannot_renew_supervision_or_revive_a_grant() {
        let next = 10_000 + registry::LEASE_MS;
        let renew = |old, new, awake| renewal_deadline(old, new, 10_000, 1000, awake);
        assert_eq!(renew(10_001, next, 5999).unwrap(), 6000);
        assert!(renew(10_001, next, 6000).is_err());
        assert!(renew(10_000, next, 1000).is_err());
        assert!(renew(10_001, next + 1, 1000).is_err());
        assert!(renew(next, next - 1, 1000).is_err());
        assert!(renew(10_001, 0, 1000).is_err());
    }

    #[test]
    fn separate_host_sleep_from_supervisor_silence() {
        let deadline = 10_000 + registry::LEASE_MS;
        let last_beat = 2_000;
        assert!(!expired(deadline, last_beat, 10_100, 2_100));
        assert!(!expired(deadline, last_beat, deadline - 1, 2_100));
        assert!(expired(deadline, last_beat, deadline, 2_100));
        assert!(!expired(deadline, last_beat, 14_999, 6_999));
        assert!(expired(deadline, last_beat, 15_000, 7_000));
    }
}

#[derive(Serialize, Deserialize)]
struct Init {
    instance: String,
    generation: String,
    expires: u64,
}

#[derive(Serialize, Deserialize)]
enum Order {
    Sign(PathBuf),
    SignStatus,
    Start(Orientations),
    Release(u64),
    Heartbeat(u64),
    Renew(u64),
    Stop,
}

#[derive(Serialize, Deserialize)]
enum Event {
    Ready,
    Signing,
    Signed,
    SigningTimeout,
    Started(Identity),
    LaunchTimeout,
    Released,
    Renewed,
    Exited(Value),
    Failed,
}

pub struct Parent {
    process: Child,
    channel: BufReader<UnixStream>,
    pub identity: Identity,
    last_beat: u64,
    started: bool,
    exit: Option<Value>,
}

impl Parent {
    pub fn spawn(run: &Instance) -> Result<(Self, UnixStream, UnixStream)> {
        let (mut local, remote) = UnixStream::pair()?;
        let (control, app_control) = UnixStream::pair()?;
        let (video, app_video) = UnixStream::pair()?;
        local.set_read_timeout(Some(Duration::from_secs(5)))?;
        local.set_write_timeout(Some(Duration::from_millis(200)))?;
        let mut process = Command::new(std::env::current_exe()?)
            .arg("__parent")
            .stdin(OwnedFd::from(remote))
            .stdout(OwnedFd::from(app_control))
            .stderr(OwnedFd::from(app_video))
            .spawn()?;
        let init = Init {
            instance: run.instance.clone(),
            generation: run.generation.clone(),
            expires: run.expires_ms,
        };
        let handshake = wire::write(&mut local, &init).and_then(|_| Identity::read(process.id()));
        let identity = match handshake {
            Ok(id) => id,
            Err(e) => {
                drop(local);
                let _ = process.wait();
                return Err(e);
            }
        };
        let mut parent = Self {
            process,
            channel: BufReader::new(local),
            identity,
            last_beat: host::awake(),
            started: false,
            exit: None,
        };
        if !matches!(parent.event()?, Event::Ready) {
            return Err(Error("parent_lost"));
        }
        Ok((parent, control, video))
    }

    fn event(&mut self) -> Result<Event> {
        let event =
            wire::read(&mut self.channel, wire::REQUEST_LIMIT).map_err(|_| Error("parent_lost"))?;
        if let Event::Exited(value) = &event {
            self.exit = Some(value.clone());
        }
        Ok(event)
    }

    fn send(&mut self, order: Order) -> Result<()> {
        wire::write(self.channel.get_mut(), &order).map_err(|_| Error("parent_lost"))
    }

    pub fn begin_sign(&mut self, path: PathBuf) -> Result<()> {
        self.beat()?;
        self.send(Order::Sign(path))?;
        match self.event()? {
            Event::Signing => Ok(()),
            Event::Failed => Err(Error("signing_failed")),
            Event::LaunchTimeout => Err(Error("launch_timeout")),
            _ => Err(Error("parent_lost")),
        }
    }

    pub fn sign_complete(&mut self) -> Result<bool> {
        self.send(Order::SignStatus)?;
        match self.event()? {
            Event::Signing => Ok(false),
            Event::Signed => Ok(true),
            Event::SigningTimeout => Err(Error("signing_timeout")),
            Event::Failed => Err(Error("signing_failed")),
            Event::LaunchTimeout => Err(Error("launch_timeout")),
            _ => Err(Error("parent_lost")),
        }
    }

    pub fn start(&mut self, orientations: Orientations) -> Result<Identity> {
        self.beat()?;
        self.send(Order::Start(orientations))?;
        match self.event()? {
            Event::Started(child) => {
                self.started = true;
                Ok(child)
            }
            Event::LaunchTimeout => Err(Error("launch_timeout")),
            _ => Err(Error("spawn_failed")),
        }
    }

    pub fn release(&mut self) -> Result<()> {
        let now = host::awake();
        self.send(Order::Release(now))?;
        self.last_beat = now;
        match self.event()? {
            Event::Released => Ok(()),
            Event::LaunchTimeout => Err(Error("launch_timeout")),
            _ => Err(Error("launch_failed")),
        }
    }

    pub fn renew(&mut self, expiry: u64) -> Result<()> {
        self.send(Order::Renew(expiry))?;
        if !matches!(self.event()?, Event::Renewed) {
            return Err(Error("parent_lost"));
        }
        Ok(())
    }

    pub fn beat(&mut self) -> Result<()> {
        let now = host::awake();
        if now - self.last_beat >= PULSE_MS {
            self.send(Order::Heartbeat(now))?;
            self.last_beat = now;
        }
        Ok(())
    }

    pub fn poll(&mut self) -> Result<bool> {
        if self.process.try_wait()?.is_none() {
            return Ok(false);
        }
        if self.exit.is_none() && self.started {
            let _ = self.event();
        }
        Ok(true)
    }

    pub fn stop(&mut self) -> Result<Option<Value>> {
        let _ = self.send(Order::Stop);
        let deadline = host::awake() + 5000;
        while !self.poll()? {
            if host::awake() >= deadline {
                // This is our own unreaped child. A suspended parent cannot
                // retain authority after the supervisor reports its exit.
                self.process.kill()?;
                self.process.wait()?;
                return Err(Error("parent_lost"));
            }
            std::thread::sleep(TICK);
        }
        Ok(self.exit.clone())
    }
}

impl Drop for Parent {
    fn drop(&mut self) {
        let _ = self.channel.get_mut().shutdown(std::net::Shutdown::Both);
        if matches!(self.process.try_wait(), Ok(None)) {
            let _ = self.stop();
        }
    }
}

/// A launch or signing child can outlive the parent before its identity
/// reaches the registry. Retain a private interlock across that window.
fn spawn_protected(
    command: &mut Command,
    base: &Path,
    run: &Instance,
    launcher: bool,
) -> Result<Child> {
    let root = base
        .parent()
        .and_then(Path::parent)
        .ok_or(Error("unsafe_storage"))?;
    let interlock = run.gate_lock(root)?;
    let fd = interlock.as_raw_fd();
    if launcher {
        command.env("APPSIM_INTERLOCK", fd.to_string());
    }
    // Only async-signal-safe fcntl runs between fork and exec. Keep the
    // descriptor private in this process and in every other spawned program.
    unsafe {
        command.pre_exec(move || {
            if libc::fcntl(fd, libc::F_SETFD, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    Ok(command.spawn()?)
}

struct App {
    process: Child,
    observer: Option<ExitObserver>,
    gate: UnixStream,
    released: bool,
    stop_started: Option<u64>,
    forced: bool,
}

impl App {
    fn spawn(base: &Path, run: &Instance, orientations: Orientations) -> Result<Self> {
        let (gate, watcher) = UnixStream::pair()?;
        // A suspended app must never block the last process able to reap it.
        gate.set_write_timeout(Some(Duration::from_millis(200)))?;
        // The two sockets arrived as stdout and stderr in this private mode.
        let control = std::io::stdout().as_fd().try_clone_to_owned()?;
        let video = std::io::stderr().as_fd().try_clone_to_owned()?;
        let home = base.join("home");
        let temp = home.join("tmp/");
        let mut command = Command::new(base.join("bin/launcher"));
        command
            .arg(base.join("app.app").join(&run.executable))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("LANG", "en_US.UTF-8")
            .env("HOME", &home)
            .env("CFFIXED_USER_HOME", &home)
            .env("TMPDIR", &temp)
            .env("APPSIM_TMP", &temp)
            .env("APPSIM_DIR", base)
            .env("APPSIM_AGENT", base.join("bin/agent.dylib"))
            .env("APPSIM_SOCK", "inherited")
            .env("APPSIM_LAUNCH_UNTIL", run.launch_deadline().to_string())
            .env("APPSIM_ORIENTATIONS", orientations.native())
            .env("APPSIM_PHONE", crate::registry::phone_settings(run.profile))
            .env(
                "APPSIM_LANGUAGE",
                run.language.map_or("", appsim::Language::tag),
            )
            .env("APPSIM_OFFLINE", if run.offline { "1" } else { "0" })
            .env(
                "APPSIM_LOOPBACK_PORT",
                run.loopback_port.map_or(String::new(), |n| n.to_string()),
            )
            .env("MallocSpaceEfficient", "1")
            .current_dir(base)
            .stdin(OwnedFd::from(watcher))
            .stdout(control)
            .stderr(video);
        if let Some(name) = crate::bundle::replacement_name(&base.join("app.app"))? {
            command.env("APPSIM_REPLACEMENT_NAME", name);
        }
        if run.profile.is_tablet() {
            command.env("APPSIM_IPAD", "1");
        }
        run.tools
            .validate(run.offline, run.loopback_port)
            .map_err(|_| Error("unsafe_storage"))?;
        let tools = run.tools.native();
        if !tools.is_empty() {
            command.env(
                "APPSIM_TOOL_OPTIONS",
                serde_json::to_string(&tools).map_err(|_| Error("unsafe_storage"))?,
            );
        }
        if run.app_rate != 0 {
            command.env("APPSIM_APP_RATE", run.app_rate.to_string());
        }
        if let Some(level) = run.console_level {
            command.env("APPSIM_CONSOLE_LEVEL", level.as_str());
        }
        if run.capture_announcements {
            command.env("APPSIM_CAPTURE_ANNOUNCEMENTS", "1");
        }
        if run.synthetic_camera {
            command.env("APPSIM_SYNTHETIC_CAMERA", "1");
        }
        if run.synthetic_microphone {
            command.env("APPSIM_SYNTHETIC_MICROPHONE", "1");
        }
        let process = spawn_protected(&mut command, base, run, true)?;
        // The launcher is still gated. It cannot inherit this descriptor.
        let observer = ExitObserver::attach(&process);
        Ok(Self {
            process,
            observer,
            gate,
            released: false,
            stop_started: None,
            forced: false,
        })
    }

    // Both ends are private to this launch on the same host. Each fixed-size
    // record carries absolute, native-endian millisecond deadlines. Receiving
    // old data after suspension cannot grant another five seconds of life.
    fn pulse(&mut self, awake_until: u64, expires: u64) -> Result<()> {
        let mut record = [0; 17];
        record[0] = b'G';
        record[1..9].copy_from_slice(&awake_until.to_ne_bytes());
        record[9..].copy_from_slice(&expires.to_ne_bytes());
        let offset = usize::from(self.released);
        self.gate.write_all(&record[offset..])?;
        self.released = true;
        Ok(())
    }

    fn stop(&mut self) {
        if self.stop_started.is_none() {
            self.stop_started = Some(host::awake());
            // This main loop is the exclusive reaper. No signals follow the
            // successful wait that consumes the direct child's exit.
            unsafe {
                libc::kill(self.process.id() as i32, libc::SIGTERM);
            }
        }
    }

    fn poll(&mut self) -> Result<Option<ExitStatus>> {
        if let Some(status) = self.process.try_wait()? {
            return Ok(Some(status));
        }
        if self
            .stop_started
            .is_some_and(|start| host::awake() - start >= GRACE)
            && !self.forced
        {
            self.process.kill()?;
            self.forced = true;
        }
        Ok(None)
    }
}

impl Drop for App {
    fn drop(&mut self) {
        if matches!(self.process.try_wait(), Ok(None)) {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }
}

struct Custody {
    // Cancel and reap the signer before releasing the parent lock on drop.
    signing: Option<signing::Job>,
    _lock: File,
    run: Instance,
    base: PathBuf,
    app: Option<App>,
    expires: u64,
    last_beat: u64,
}

impl Custody {
    fn expired(&self) -> bool {
        expired(
            self.expires,
            self.last_beat,
            host::continuous(),
            host::awake(),
        )
    }

    fn execute(&mut self, order: Order) -> Result<Option<Event>> {
        match order {
            Order::Heartbeat(sent) => {
                let deadline = pulse_deadline(self.last_beat, sent, host::awake())?;
                self.last_beat = sent;
                if let Some(app) = &mut self.app
                    && app.released
                    && app.pulse(deadline, self.expires).is_err()
                {
                    // Keep the normal wait path if the app exited during a write.
                    app.stop();
                }
                Ok(None)
            }
            Order::Renew(expiry) => {
                let deadline = renewal_deadline(
                    self.expires,
                    expiry,
                    host::continuous(),
                    self.last_beat,
                    host::awake(),
                )?;
                // Release carries the latest lease. Once released, publish
                // any advance before acknowledging it, even between beats.
                if expiry > self.expires
                    && let Some(app) = &mut self.app
                    && app.released
                    && (app.stop_started.is_some() || app.pulse(deadline, expiry).is_err())
                {
                    // Preserve the normal wait path and withhold the ACK.
                    app.stop();
                    return Ok(Some(Event::Failed));
                }
                self.expires = expiry;
                Ok(Some(Event::Renewed))
            }
            // The supervisor can be descheduled at any handoff. Consult
            // our own immutable admission record before acting on its order.
            Order::Sign(_) | Order::SignStatus | Order::Start(_) | Order::Release(_)
                if host::continuous() >= self.run.launch_deadline() =>
            {
                Ok(Some(Event::LaunchTimeout))
            }
            // Only respond to a matching poll. An asynchronous completion
            // must never be consumed as the acknowledgement of a renewal.
            Order::Sign(path) if self.app.is_none() && self.signing.is_none() => {
                self.signing = Some(signing::Job::start(
                    self.base.clone(),
                    self.run.clone(),
                    path,
                )?);
                Ok(Some(Event::Signing))
            }
            Order::SignStatus if self.app.is_none() => {
                let job = self.signing.as_mut().ok_or(Error("invalid_request"))?;
                match job.complete() {
                    Ok(false) => Ok(Some(Event::Signing)),
                    Ok(true) => {
                        self.signing = None;
                        Ok(Some(Event::Signed))
                    }
                    Err(Error("signing_timeout")) => Ok(Some(Event::SigningTimeout)),
                    Err(err) => Err(err),
                }
            }
            Order::Start(orientations) if self.app.is_none() && self.signing.is_none() => {
                let app = App::spawn(&self.base, &self.run, orientations)?;
                let identity = Identity::read(app.process.id())?;
                host::pause("before-child-report", Some(app.process.id()));
                self.app = Some(app);
                Ok(Some(Event::Started(identity)))
            }
            Order::Release(sent) => {
                let deadline = pulse_deadline(self.last_beat, sent, host::awake())?;
                self.last_beat = sent;
                let app = self.app.as_mut().ok_or(Error("spawn_failed"))?;
                if app.released {
                    return Err(Error("conflict"));
                }
                app.pulse(deadline, self.expires)?;
                Ok(Some(Event::Released))
            }
            _ => Err(Error("invalid_request")),
        }
    }
}

pub fn run() -> Result<()> {
    // stdin is a private, full-duplex socket in this mode, never a terminal.
    let mut channel = unsafe { UnixStream::from_raw_fd(0) };
    channel.set_read_timeout(Some(Duration::from_secs(5)))?;
    channel.set_write_timeout(Some(Duration::from_millis(300)))?;
    let mut input = BufReader::new(channel.try_clone()?);
    let init: Init = wire::read(&mut input, wire::REQUEST_LIMIT)?;
    let db = Registry::open()?;
    let run = db.load(&init.instance)?;
    if run.generation != init.generation
        || run.stage != "preparing"
        || run.supervisor.as_ref().map(|p| p.pid) != Some(unsafe { libc::getppid() })
    {
        return Err(Error("denied"));
    }
    let mut custody = Custody {
        signing: None,
        _lock: registry::lock(&db.root, &run.generation, "parent")?,
        base: run.verify_data(&db.root)?,
        run,
        app: None,
        expires: init.expires,
        last_beat: host::awake(),
    };
    drop(db);
    wire::write(&mut channel, &Event::Ready)?;
    let (sender, inbox) = mpsc::sync_channel(8);
    std::thread::spawn(move || {
        while let Ok(order) = wire::read::<Order>(&mut input, wire::REQUEST_LIMIT) {
            if sender.send(order).is_err() {
                break;
            }
        }
    });
    let mut stopping = false;
    loop {
        if let Some(app) = &mut custody.app
            && let Some(status) = app.poll()?
        {
            let mut exit = json!({
                "code":status.code(),"signal":status.signal(),"forced":app.forced
            });
            if let Some(observer) = app.observer.take()
                && let Some(observation) = observer.finish(app.stop_started.is_some())
            {
                exit["observation"] = observation;
            }
            let _ = wire::write(&mut channel, &Event::Exited(exit));
            return Ok(());
        }
        if stopping || custody.expired() {
            stopping = true;
            let Some(app) = &mut custody.app else {
                return Ok(());
            };
            app.stop();
            std::thread::sleep(TICK);
            continue;
        }
        // Orders (including stop and channel loss) wake this wait directly.
        // Poll less often between heartbeats, without extending either lease.
        let wait = if custody
            .app
            .as_ref()
            .is_some_and(|app| app.released && app.stop_started.is_none())
        {
            let owner = custody.expires.saturating_sub(host::continuous());
            let guard = (custody.last_beat + SILENCE).saturating_sub(host::awake());
            Duration::from_millis(100.min(owner).min(guard))
        } else {
            TICK
        };
        match inbox.recv_timeout(wait) {
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) | Ok(Order::Stop) => stopping = true,
            Ok(order) => {
                if custody.expired() {
                    stopping = true;
                    continue;
                }
                match custody.execute(order) {
                    Ok(Some(event)) => wire::write(&mut channel, &event)?,
                    Ok(None) => {}
                    Err(error) => {
                        let _ = wire::write(&mut channel, &Event::Failed);
                        return Err(error);
                    }
                }
            }
        }
    }
}
