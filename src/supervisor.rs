use crate::agent::{self, Agent};
use crate::orientation::Orientations;
use crate::parent::Parent;
use crate::registry::{self, Instance, Registry};
use crate::{bundle, endpoints, engine, host, storage};
use appsim::transport::Timed;
use appsim::wire::{self, Error, Request, Result};
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{self, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender, TrySendError};
use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

mod pointer;

const POLL: Duration = Duration::from_millis(20);
const HEALTH_RETRY_MS: u64 = 100;

#[derive(Deserialize)]
struct Bootstrap {
    instance: String,
    generation: String,
    auth: String,
    path: PathBuf,
    initial_url: Option<String>,
}

struct Job {
    request: Request,
    deadline: u64,
    response: SyncSender<Result<Value>>,
    pointer: Option<Weak<pointer::Link>>,
}

enum Event {
    Stop,
    Channel,
    Health(&'static str),
    AgentLost(Error),
    AppRate(u8, SyncSender<Result<()>>),
    Renew(Box<Job>),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Exchange {
    Live,
    Management,
    PriorityStop,
}

struct Access {
    run: Instance,
    // Publish the verified staging copy's declaration only after the
    // generation-specific native capabilities have been confirmed.
    orientations: OnceLock<Orientations>,
    jobs: SyncSender<Job>,
    events: SyncSender<Event>,
    stop: AtomicBool,
    pointer_active: AtomicBool,
    expires: AtomicU64,
    video: UnixStream,
}

impl Access {
    fn expired(&self) -> bool {
        host::continuous() >= self.expires.load(Ordering::Acquire)
    }

    fn termination(&self, now: u64, starting: bool) -> Option<&'static str> {
        if self.stop.load(Ordering::Acquire) {
            Some("requested")
        } else if now >= self.expires.load(Ordering::Acquire) {
            Some("owner_expired")
        } else if starting && now >= self.run.launch_deadline() {
            Some("launch_timeout")
        } else {
            None
        }
    }

    fn submit(&self, req: Request, pointer: Option<Weak<pointer::Link>>) -> Result<Value> {
        let (response, result) = mpsc::sync_channel(1);
        let timeout = req.timeout_ms;
        let mutation = wire::changes_ui(&req.cmd) || req.cmd == "renew";
        let job = Job {
            request: req,
            deadline: host::continuous() + timeout,
            response,
            pointer,
        };
        if job.request.v == 1 {
            self.run.authorize(&job.request.auth, "owner")?;
            job.request.fields(&[])?;
            match job.request.cmd.as_str() {
                "stop" => {
                    // Wake a sleeping monitor. A full queue already wakes it,
                    // and the flag takes priority over every queued event.
                    if !self.stop.swap(true, Ordering::AcqRel) {
                        let _ = self.events.try_send(Event::Stop);
                    }
                    return Ok(json!({"accepted":true}));
                }
                "renew" => self
                    .events
                    .try_send(Event::Renew(Box::new(job)))
                    .map_err(|_| Error("busy"))?,
                _ => return Err(Error("unknown_command")),
            }
        } else {
            agent::validate(&job.request)?;
            self.run
                .authorize(&job.request.auth, agent::required_access(&job.request.cmd))?;
            if self.expired() || self.stop.load(Ordering::Acquire) {
                return Err(Error("expired"));
            }
            let orientations = self
                .orientations
                .get()
                .ok_or(Error("not_ready"))?
                .supported();
            if job.request.cmd == "rotate"
                && !orientations.contains(&job.request.arg("orientation")?)
            {
                return Err(Error("unsupported"));
            }
            let camera = self.run.synthetic_camera;
            let microphone = self.run.synthetic_microphone;
            if job.request.cmd == "camera_source" && !camera {
                return Err(Error("unsupported"));
            }
            if matches!(job.request.cmd.as_str(), "microphone" | "microphone_source") && !microphone
            {
                return Err(Error("unsupported"));
            }
            if job.request.cmd == "console" && self.run.console_level.is_none() {
                return Err(Error("unsupported"));
            }
            if job.request.cmd == "announcements" && !self.run.capture_announcements {
                return Err(Error("unsupported"));
            }
            if !self.run.tools.allows(&job.request.cmd) {
                return Err(Error("unsupported"));
            }
            if job.request.cmd == "hello" {
                let mut commands = [wire::LIVE_READS, wire::LIVE_MUTATIONS].concat();
                commands.retain(|cmd| self.run.tools.allows(cmd));
                if !camera {
                    commands.retain(|cmd| *cmd != "camera_source");
                }
                if !microphone {
                    commands.retain(|cmd| !matches!(*cmd, "microphone" | "microphone_source"));
                }
                if self.run.console_level.is_none() {
                    commands.retain(|cmd| *cmd != "console");
                }
                if !self.run.capture_announcements {
                    commands.retain(|cmd| *cmd != "announcements");
                }
                let mut hello = json!({
                    "engine":"appsim","version":env!("CARGO_PKG_VERSION"),"protocol":2,
                    "instance":self.run.instance,"generation":self.run.generation,"build":self.run.build,
                    "bundle":self.run.bundle,"orientations":orientations,
                    "supports_connected_simulation":true,"supports_camera_png":true,"supports_microphone_wav":true,
                    "supports_tree_containers":true,"supports_location_services":true,
                    "can_drive":self.run.authorize(&job.request.auth, "drive").is_ok(),
                    "commands":commands,"synthetic_camera":camera,
                    "synthetic_microphone":microphone,
                    "stream_scales":[1,2,3],"capture_scales":[1,2,3],
                    "profile":self.run.profile,"offline":self.run.offline,
                    "language":self.run.language,
                    "loopback_port":self.run.loopback_port,
                    "fidelity":registry::fidelity(self.run.capture_announcements, microphone, self.run.profile, self.run.tools)
                });
                if commands.contains(&"key") {
                    hello["edit_keys"] = json!(appsim::EditKey::ALL);
                }
                if let Some(level) = self.run.console_level {
                    hello["console_level"] = json!(level);
                }
                if self.run.capture_announcements {
                    hello["capture_announcements"] = true.into();
                }
                if self.run.tools.metro_port.is_some() {
                    // The dev server observes the staged identifier, which
                    // differs from the input bundle and is unique per home.
                    hello["metro_app_id"] = self.run.prepared_bundle_id().into();
                }
                self.run.tools.advertise(&mut hello);
                return Ok(hello);
            }
            if wire::changes_ui(&job.request.cmd) {
                let mut db = Registry::open()?;
                if let Some(status) = db.admit(&job.request, None)? {
                    return Ok(status);
                }
                if let Err(TrySendError::Full(job) | TrySendError::Disconnected(job)) =
                    self.jobs.try_send(job)
                {
                    db.finish(&job.request.ticket, &Err(Error("busy")))?;
                    return Err(Error("busy"));
                }
            } else {
                self.jobs.try_send(job).map_err(|_| Error("busy"))?;
            }
        }
        result
            .recv_timeout(Duration::from_millis(timeout + 300))
            .unwrap_or(Err(Error(if mutation {
                "outcome_unknown"
            } else {
                "deadline"
            })))
    }

    fn handle(&self, socket: &mut UnixStream, kind: Exchange) -> Result<()> {
        // The reserved stop exchange runs on the management acceptor, never
        // the supervisor loop. Cap the entire exchange, including slow input.
        let priority = kind == Exchange::PriorityStop;
        let budget = if priority {
            Duration::from_millis(200)
        } else {
            Duration::from_secs(5)
        };
        let end = Instant::now() + budget;
        socket.set_read_timeout(Some(budget))?;
        socket.set_write_timeout(Some(budget.min(Duration::from_secs(2))))?;
        let mut input = Timed::new(&*socket);
        input.until(Some(end));
        let mut input = BufReader::new(input);
        let request: Request = wire::read(&mut input, wire::REQUEST_LIMIT)?;
        request.validate(kind == Exchange::Live)?;
        if priority && request.cmd != "stop" {
            return Err(Error("busy"));
        }
        if request.instance != self.run.instance || request.generation != self.run.generation {
            return Err(Error("stale_generation"));
        }
        if request.v == 2 && request.cmd == "stream" {
            agent::validate(&request)?;
            self.run.authorize(&request.auth, "read")?;
            if self.expired() || self.stop.load(Ordering::Acquire) {
                return Err(Error("expired"));
            }
            return agent::send_viewer(
                &self.video,
                socket,
                request.args["fps"].as_u64().unwrap_or(30) as u8,
                request.args["scale"].as_u64().unwrap_or(1) as u8,
            );
        }
        if request.v == 2 && request.cmd == "pointer" {
            return pointer::serve(self, socket, &mut input, request);
        }
        let output = self.submit(request, None)?;
        let mut writer = Timed::private(socket)?;
        writer.until(Some(if priority {
            end
        } else {
            Instant::now() + Duration::from_secs(2)
        }));
        wire::write(&mut writer, &json!({"ok":output}))
    }
}

fn listen(listener: UnixListener, access: Arc<Access>, management: bool) {
    let clients = Arc::new(AtomicUsize::new(0));
    let (kind, limit) = if management {
        (Exchange::Management, 4)
    } else {
        (Exchange::Live, 8)
    };
    for connection in listener.incoming() {
        let Ok(mut stream) = connection else {
            break;
        };
        // A slow or incomplete request cannot hold the lifecycle loop.
        if clients.fetch_add(1, Ordering::AcqRel) >= limit {
            clients.fetch_sub(1, Ordering::AcqRel);
            // Four incomplete requests must not strand an owner during a
            // database outage. No new worker, registry I/O or UI queue here.
            let result = if management {
                access.handle(&mut stream, Exchange::PriorityStop)
            } else {
                Err(Error("busy"))
            };
            if let Err(error) = result {
                let _ = wire::write(&mut stream, &json!({"error":error.0}));
            }
            continue;
        }
        let access = access.clone();
        let clients = clients.clone();
        std::thread::spawn(move || {
            if let Err(error) = access.handle(&mut stream, kind) {
                let _ = wire::write(&mut stream, &json!({"error":error.0}));
            }
            clients.fetch_sub(1, Ordering::AcqRel);
        });
    }
}

fn agent_job(
    agent: &mut Agent,
    contacts: &mut pointer::Contacts,
    db: &Registry,
    access: &Access,
    job: &Job,
) -> Result<Value> {
    let req = &job.request;
    let mutation = wire::changes_ui(&req.cmd);
    let result = (|| {
        if access.stop.load(Ordering::Acquire) || access.expired() {
            return Err(Error("expired"));
        }
        if job.deadline <= host::continuous() {
            return Err(Error("deadline"));
        }
        if mutation {
            host::pause("queued", None);
            if job.deadline <= host::continuous() {
                return Err(Error("deadline"));
            }
            db.dispatch(&req.ticket)?;
            host::pause("dispatching", None);
        }
        contacts.poll(agent, access);
        let deadline = job.deadline.min(access.expires.load(Ordering::Acquire));
        if access.stop.load(Ordering::Acquire) {
            return Err(Error("canceled"));
        }
        if host::continuous() >= deadline {
            return Err(Error("deadline"));
        }
        let result = if req.cmd == "pointer" {
            contacts.call(agent, access, job, deadline)
        } else {
            agent.call(&req.cmd, &req.args, &req.generation, deadline)
        };
        if req.cmd == "app_rate" && result.is_ok() {
            // This worker serializes changes. Only the monitor writes the
            // instance record. A success covers both UI and relaunch state.
            let fps = wire::app_rate(&req.args["fps"])?;
            let (tx, rx) = mpsc::sync_channel(1);
            access
                .events
                .try_send(Event::AppRate(fps, tx))
                .map_err(|_| Error("busy"))?;
            rx.recv_timeout(Duration::from_millis(
                deadline.saturating_sub(host::continuous()),
            ))
            .map_err(|_| Error("deadline"))??;
        }
        if mutation {
            host::pause("after-ui", None);
        }
        match result {
            Err(Error(
                "stale_geometry" | "stale_target" | "outside_surface" | "no_surface" | "no_focus"
                | "deadline" | "invalid_request" | "unsupported" | "conflict" | "canceled",
            )) => result,
            // The permission store returns this error only before its atomic
            // publication. A transport failure or a missing receipt after
            // publication must still leave the operation uncertain.
            Err(Error("storage_failed")) if req.cmd == "permission" && agent.synchronized() => {
                result
            }
            // Only the pre-edit size check guarantees that no key was
            // applied. A generic oversized response could follow a mutation.
            Err(Error("clipboard_oversize")) if req.cmd == "key" && agent.synchronized() => {
                Err(Error("oversize"))
            }
            Err(_) if mutation => Err(Error("outcome_unknown")),
            _ => result,
        }
    })();
    if mutation {
        db.finish(&req.ticket, &result)
            .map_err(|_| Error("outcome_unknown"))?;
    }
    result
}

// A missed UI probe can consume its full one-second interval. Leave the
// control worker a bounded window to serve diagnostics and other queued
// reads before another probe. This never extends a request or an owner lease.
fn next_probe_at(start: u64, finish: u64, ready: bool, missed: bool) -> u64 {
    if missed {
        (start + 1_000).max(finish + 100)
    } else if ready {
        start + 1_000
    } else {
        start + 50
    }
}

fn drive(
    stream: UnixStream,
    pid: i32,
    access: &Access,
    jobs: Receiver<Job>,
    orientations: Orientations,
) -> Result<()> {
    let mut agent = Agent::attach(
        stream,
        pid,
        agent::Features {
            synthetic_camera: access.run.synthetic_camera,
            synthetic_microphone: access.run.synthetic_microphone,
            console_level: access.run.console_level,
            capture_announcements: access.run.capture_announcements,
            tools: access.run.tools.native(),
        },
    )?;
    access
        .orientations
        .set(orientations)
        .map_err(|_| Error("conflict"))?;
    let db = Registry::open()?;
    let send = |event| access.events.send(event).map_err(|_| Error("disconnected"));
    send(Event::Channel)?;
    host::pause("first-probe", Some(pid as u32));
    let mut next_probe = 0;
    let mut misses = 0;
    let mut ready = false;
    let mut contacts = pointer::Contacts::default();
    while !access.stop.load(Ordering::Acquire) {
        contacts.poll(&mut agent, access);
        let now = host::continuous();
        if now >= next_probe {
            match agent.call("geometry", &json!({}), &access.run.generation, now + 1000) {
                Ok(_) => {
                    misses = 0;
                    ready = true;
                    send(Event::Health("interactive"))?;
                }
                Err(Error("no_surface")) => {
                    misses = 0;
                    ready = false;
                    send(Event::Health("no_surface"))?;
                }
                Err(Error("ui_stalled" | "deadline")) => {
                    misses += 1;
                    if misses >= 3 {
                        send(Event::Health("stalled"))?;
                    }
                }
                Err(error) => return Err(error),
            }
            next_probe = next_probe_at(now, host::continuous(), ready, misses > 0);
        }
        let mut wait = next_probe.saturating_sub(host::continuous());
        if contacts.active() {
            wait = wait.min(50);
        }
        match jobs.recv_timeout(Duration::from_millis(wait)) {
            Ok(job) => {
                let result = agent_job(&mut agent, &mut contacts, &db, access, &job);
                let lost = !agent.synchronized()
                    || matches!(
                        result,
                        Err(Error("disconnected" | "invalid_agent_response"))
                    );
                let _ = job.response.send(result);
                if lost {
                    return Err(Error("disconnected"));
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    }
    contacts.cancel(&mut agent, access);
    Ok(())
}

fn renew(
    db: &mut Registry,
    run: &mut Instance,
    access: &Access,
    parent: &mut Parent,
    job: &Job,
) -> Result<Value> {
    let req = &job.request;
    if let Some(status) = db.admit(req, None)? {
        return Ok(status);
    }
    let result = (|| {
        if access.expired() || access.stop.load(Ordering::Acquire) {
            return Err(Error("expired"));
        }
        if host::continuous() >= job.deadline {
            return Err(Error("deadline"));
        }
        db.dispatch(&req.ticket)?;
        let expiry = host::continuous() + registry::LEASE_MS;
        let previous = std::mem::replace(&mut run.expires_ms, expiry);
        if let Err(error) = db.save(run) {
            run.expires_ms = previous;
            return Err(error);
        }
        parent.renew(expiry).map_err(|_| Error("outcome_unknown"))?;
        access.expires.store(expiry, Ordering::Release);
        Ok(json!({"expires_ms":expiry}))
    })();
    db.finish(&req.ticket, &result)?;
    result
}

/// Copy and hash on a scoped worker, so even a large bundle cannot starve
/// the supervisor's heartbeat or lease renewals. Only the parent spawns tools.
fn prepare(
    db: &mut Registry,
    run: &mut Instance,
    path: PathBuf,
    parent: &mut Parent,
    access: &Access,
    events: &Receiver<Event>,
) -> Result<Orientations> {
    let base = run.verify_dir(&db.root)?;
    let snapshot = run.clone();
    std::thread::scope(|scope| {
        let (sign, requests) = mpsc::sync_channel::<(PathBuf, SyncSender<()>)>(0);
        let worker = scope.spawn(move || {
            host::pause("copying", None);
            bundle::prepare(&path, &base, &snapshot, |item| {
                let (reply, response) = mpsc::sync_channel(1);
                sign.send((item.to_owned(), reply))
                    .map_err(|_| Error("canceled"))?;
                // A dropped acknowledgement aborts preparation before publication.
                response.recv().map_err(|_| Error("parent_lost"))
            })
        });
        let mut signing: Option<SyncSender<()>> = None;
        while !worker.is_finished() {
            if let Some(reason) = access.termination(host::continuous(), true) {
                return Err(Error(reason));
            }
            if parent.poll()? {
                return Err(Error("parent_lost"));
            }
            parent.beat()?;
            if let Ok(Event::Renew(job)) = events.try_recv() {
                let result = renew(db, run, access, parent, &job);
                let _ = job.response.send(result);
            }
            if let Some(reply) = signing.take() {
                if parent.sign_complete()? {
                    if let Some(reason) = access.termination(host::continuous(), true) {
                        return Err(Error(reason));
                    }
                    reply.send(()).map_err(|_| Error("preparation_failed"))?;
                } else {
                    signing = Some(reply);
                    std::thread::sleep(POLL);
                }
            } else if let Ok((item, reply)) = requests.recv_timeout(POLL) {
                parent.begin_sign(item)?;
                signing = Some(reply);
            }
        }
        worker.join().map_err(|_| Error("preparation_failed"))?
    })
}

fn monitor(
    db: &mut Registry,
    run: &mut Instance,
    parent: &mut Parent,
    access: &Access,
    events: Receiver<Event>,
) -> Result<&'static str> {
    let mut loss = None;
    let mut report_at = None;
    loop {
        if let Some(reason) = access.termination(host::continuous(), run.stage != "running") {
            return Ok(reason);
        }
        if parent.poll()? {
            return Ok("app_exit");
        }
        if let Some((when, reason)) = loss
            && host::awake() >= when
        {
            return Ok(reason);
        }
        parent.beat()?;
        // Healthy runs need only a fallback check for a lost parent.
        // Input, health, renewal and stop have their own wake paths.
        let wait = if run.stage == "running" && loss.is_none() && report_at.is_none() {
            Duration::from_millis(100.min(run.expires_ms.saturating_sub(host::continuous())))
        } else {
            POLL
        };
        let health = match events.recv_timeout(wait) {
            Ok(Event::Stop) => return Ok("requested"),
            Ok(Event::AppRate(fps, reply)) => {
                let result = if run.app_rate == fps && report_at.is_none() {
                    Ok(())
                } else {
                    run.app_rate = fps;
                    let saved = db.save(run);
                    report_at = saved.is_err().then(|| host::continuous() + HEALTH_RETRY_MS);
                    saved
                };
                let _ = reply.send(result);
                None
            }
            Ok(Event::Channel) => Some("channel_ready"),
            Ok(Event::Health(health)) => Some(health),
            Ok(Event::AgentLost(error)) => {
                // Allow a concurrent exit receipt to establish the actual cause.
                let reason = if error.0 == "disconnected" {
                    "channel_lost"
                } else {
                    error.0
                };
                loss = Some((host::awake() + 250, reason));
                Some("disconnected")
            }
            Ok(Event::Renew(job)) => {
                let result = renew(db, run, access, parent, &job);
                let _ = job.response.send(result);
                None
            }
            Err(mpsc::RecvTimeoutError::Timeout) => None,
            Err(_) => return Err(Error("disconnected")),
        };
        // A delayed first UI response must not disable the startup limit
        // by changing the stage to running after the deadline.
        let now = host::continuous();
        if let Some(reason) = access.termination(now, run.stage != "running") {
            return Ok(reason);
        }
        if health.is_some_and(|value| run.observe_health(value, now)) {
            report_at.get_or_insert(now);
        }
        // Coalesce pending observations, including the first handshake. A
        // retry must use the current instance and preserve its probe time.
        // Never replay a lease, launch, input or stop through this path.
        if report_at.is_some_and(|due| now >= due) {
            report_at = (!db.try_save_health(run)?).then_some(now + HEALTH_RETRY_MS);
        }
    }
}

// Send the entire generation-specific prefix before releasing the launcher.
// The private socket has no competing writer. A failed or partial write must
// abort startup, never turn a requested deep link into an ordinary launch.
fn send_launch_options(control: &UnixStream, url: Option<String>) -> Result<()> {
    let text = url.as_deref().unwrap_or_default();
    if url.is_some() {
        wire::custom_scheme(text)?;
    }
    let mut out = Timed::private(control)?;
    out.until(Some(Instant::now() + Duration::from_millis(500)));
    let length = u16::try_from(text.len()).map_err(|_| Error("invalid_request"))?;
    out.write_all(b"ASL\x01")?;
    out.write_all(&length.to_be_bytes())?;
    out.write_all(text.as_bytes())?;
    Ok(())
}

fn supervise(
    db: &mut Registry,
    run: &mut Instance,
    path: PathBuf,
    initial_url: Option<String>,
) -> Result<&'static str> {
    run.bind_gate(&db.root)?;
    storage::allocate(db, run)?;
    let (mut parent, control, video) = Parent::spawn(run)?;
    run.parent = Some(parent.identity.clone());
    db.save(run)?;
    let listeners = endpoints::publish(db, run)?;
    let (jobs, queue) = mpsc::sync_channel(32);
    let (sender, events) = mpsc::sync_channel(32);
    let access = Arc::new(Access {
        run: run.clone(),
        orientations: OnceLock::new(),
        jobs,
        events: sender,
        stop: AtomicBool::new(false),
        pointer_active: AtomicBool::new(false),
        expires: AtomicU64::new(run.expires_ms),
        video,
    });
    for (management, listener) in [true, false].into_iter().zip(listeners) {
        let handler = access.clone();
        std::thread::spawn(move || listen(listener, handler, management));
    }
    let result = (|| {
        let orientations = prepare(db, run, path, &mut parent, &access, &events)?;
        if let Some(reason) = access.termination(host::continuous(), true) {
            return Ok(reason);
        }
        run.stage = "starting".into();
        db.save(run)?;
        let child = parent.start(orientations)?;
        let pid = child.pid;
        host::pause("pre-publication", Some(pid as u32));
        run.child = Some(child);
        db.save(run)?;
        host::pause("pre-release", Some(pid as u32));
        if let Some(reason) = access.termination(host::continuous(), true) {
            return Ok(reason);
        }
        send_launch_options(&control, initial_url)?;
        if let Some(reason) = access.termination(host::continuous(), true) {
            return Ok(reason);
        }
        parent.release()?;
        host::pause("released", Some(pid as u32));
        let ui = access.clone();
        std::thread::spawn(move || {
            if let Err(error) = drive(control, pid, &ui, queue, orientations) {
                let _ = ui.events.send(Event::AgentLost(error));
            }
        });
        monitor(db, run, &mut parent, &access, events)
    })();
    access.stop.store(true, Ordering::Release);
    run.stage = "stopping".into();
    run.reason = Some(result.unwrap_or_else(|e| e.0).into());
    let saved = db.save(run);
    host::pause("stopping", None);
    // Give a responsive UI a bounded chance to deliver touchesCancelled
    // before stopping the app. A stalled UI must not postpone termination.
    let until = Instant::now() + Duration::from_millis(200);
    while access.pointer_active.load(Ordering::Acquire) && Instant::now() < until {
        std::thread::sleep(Duration::from_millis(5));
    }
    run.exit = parent.stop()?;
    if run.exit.is_none() && run.child.is_some() {
        return Err(Error("parent_lost"));
    }
    saved?;
    result
}

pub fn run() -> Result<()> {
    let init: Bootstrap = wire::read(&mut io::stdin().lock(), wire::REQUEST_LIMIT)?;
    let mut db = Registry::open()?;
    std::env::set_current_dir(&db.root)?;
    let _lock = registry::lock(&db.root, &init.instance, "owner")?;
    let mut run = db.load(&init.instance)?;
    run.authorize(&init.auth, "owner")?;
    if run.generation != init.generation
        || run.stage != "reserved"
        || run.boot != host::boot()?
        || host::continuous() >= run.expires_ms
    {
        return Err(Error("stale_generation"));
    }
    run.supervisor = Some(host::Identity::read(std::process::id())?);
    run.stage = "preparing".into();
    db.save(&mut run)?;
    let outcome = supervise(&mut db, &mut run, init.path, init.initial_url);
    run.reason = Some(outcome.unwrap_or_else(|error| error.0).into());
    let confirmed = registry::lock(&db.root, &run.generation, "parent").and_then(|_custody| {
        engine::confirm_exit(&db, &mut run)?;
        storage::finish_allocation(&db, &run)?;
        endpoints::remove(&db, &run)
    });
    run.health = "unavailable".into();
    run.storage = "retained".into();
    if confirmed.is_ok() {
        run.stage = "exited".into();
        run.cleanup = "complete".into();
    } else {
        run.cleanup = "blocked".into();
    }
    db.retire(&run)?;
    db.save(&mut run)?;
    #[cfg(all(feature = "test-hooks", debug_assertions))]
    {
        drop(_lock);
        host::pause("retired-owner", None);
    }
    confirmed
}

#[cfg(test)]
mod tests {
    use super::next_probe_at;

    #[test]
    fn a_timed_out_probe_leaves_room_for_worker_reads() {
        // Preserve the original cadence on a healthy or still-launching app.
        assert_eq!(next_probe_at(100, 120, false, false), 150);
        assert_eq!(next_probe_at(100, 120, true, false), 1_100);
        for ready in [false, true] {
            assert_eq!(next_probe_at(100, 130, ready, true), 1_100);
            assert_eq!(next_probe_at(100, 1_100, ready, true), 1_200);
            assert_eq!(next_probe_at(100, 1_455, ready, true), 1_555);
        }
    }
}
