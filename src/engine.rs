//! Management is usable before the app starts and after the supervisor exits.
use crate::registry::{self, Instance, Registry};
use crate::{agent, bundle, endpoints, host, storage};
use appsim::transport::Timed;
use appsim::wire::{self, Error, Request, Result};
use serde_json::{Value, json};
use std::fs;
use std::io::{self, BufReader, Read, Write};
use std::os::fd::{AsFd, AsRawFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

pub fn manage(req: &Request) -> Result<Value> {
    match manage_with_storage(req) {
        Err(Error("busy" | "storage_failed" | "io_failed")) if req.cmd == "stop" => {
            emergency_stop(req)
        }
        result => result,
    }
}

fn requested_profile(req: &Request) -> Result<Option<appsim::PhoneProfile>> {
    req.args
        .get("profile")
        .cloned()
        .map(serde_json::from_value)
        .transpose()
        .map_err(|_| Error("invalid_request"))
}

fn manage_with_storage(req: &Request) -> Result<Value> {
    if req.cmd == "inspect" {
        req.fields(&["path", "profile"])?;
        let profile = requested_profile(req)?.unwrap_or_default();
        return Ok(bundle::inspect(Path::new(req.arg("path")?), profile)?.describe());
    }
    let mut db = Registry::open()?;
    match req.cmd.as_str() {
        "reserve" => {
            req.fields(&[])?;
            db.reserve(&req.auth)
        }
        "operation" | "cancel" => {
            req.fields(&[])?;
            db.operation(req)
        }
        "list" => {
            req.fields(&[])?;
            db.list(&req.auth)
        }
        "previous" => {
            req.fields(&[])?;
            db.previous(req)
        }
        "history" => {
            req.fields(&[])?;
            db.history(req)
        }
        "clear_history" => {
            req.fields(&[])?;
            db.get(req, "owner")?;
            if let Some(receipt) = db.admit(req, None)? {
                return Ok(receipt);
            }
            db.dispatch(&req.ticket)?;
            let result = db.history(req);
            db.finish(&req.ticket, &result)?;
            result
        }
        "diagnostic_report" => {
            req.fields(&[])?;
            let run = db.get(req, "owner")?;
            if !run.tools.diagnostics {
                return Err(Error("unsupported"));
            }
            let status = serde_json::from_value(run.status())?;
            let report = appsim::DiagnosticReport::from_status(&status)
                .map_err(|_| Error("unsafe_storage"))?;
            Ok(json!(report))
        }
        "data_sources" | "data_content" | "data_table" => {
            let run = db.get(req, "owner")?;
            if !run.tools.inspect_data {
                return Err(Error("unsupported"));
            }
            if !matches!(run.storage.as_str(), "allocated" | "retained") || run.home_id.is_none() {
                return Err(Error("not_ready"));
            }
            let reply = crate::app_data::read(req, &run, &db.root)?;
            // A concurrent dispose or relaunch must not feed an old snapshot
            // to a client currently observing a different home.
            let current = db.get(req, "owner")?;
            if current.storage_id != run.storage_id
                || current.home_id != run.home_id
                || !matches!(current.storage.as_str(), "allocated" | "retained")
            {
                return Err(Error("conflict"));
            }
            Ok(reply)
        }
        "launch" | "relaunch" => launch(&mut db, req),
        "clone" => clone_instance(&mut db, req),
        "grant" => {
            req.fields(&["role"])?;
            let run = db.get(req, "owner")?;
            Ok(json!({"auth":run.grant(&req.auth,req.arg("role")?)?}))
        }
        "status" => {
            req.fields(&[])?;
            let run = db.get(req, "read")?;
            let mut value = run.status();
            if !run.quiescent()
                && let Some(identity) = &run.supervisor
            {
                match identity.alive() {
                    Ok(true) => {}
                    Ok(false) => {
                        value["health"] = "disconnected".into();
                        value["reconcile_required"] = true.into();
                    }
                    Err(_) => {
                        value["health"] = "unknown".into();
                        value["reconcile_required"] = true.into();
                    }
                }
            }
            Ok(value)
        }
        "reconcile" => {
            req.fields(&[])?;
            let run = db.get(req, "owner")?;
            reconcile(&db, &run)
        }
        "stop" | "renew" => {
            req.fields(&[])?;
            let run = db.get(req, "owner")?;
            if req.cmd == "stop" && run.quiescent() {
                return Ok(run.status());
            }
            if req.cmd == "stop"
                && (run.supervisor.is_none()
                    || run
                        .supervisor
                        .as_ref()
                        .is_some_and(|p| p.alive() == Ok(false)))
            {
                return reconcile(&db, &run);
            }
            forward(&db, &run, req)
        }
        "dispose" => {
            req.fields(&[])?;
            let run = db.get(req, "dispose")?;
            let _lock = registry::lock(&db.root, &run.instance, "owner")?;
            let _custody = registry::lock(&db.root, &run.generation, "parent")?;
            let mut run = db.get(req, "dispose")?;
            if !run.quiescent() {
                return Err(Error("busy"));
            }
            endpoints::ensure_absent(&db, &run)?;
            db.cancel_abandoned_disposals(&run)?;
            if let Some(status) = db.admit(req, None)? {
                return Ok(status);
            }
            if matches!(run.storage.as_str(), "disposing" | "disposed") {
                let result = if run.storage == "disposed" {
                    Ok(run.status())
                } else {
                    Err(Error("busy"))
                };
                // This request needs no side effect, even if an older
                // removal is in progress. Complete directly from the queue.
                db.finish(&req.ticket, &result)?;
                if db.operation(req)?["state"] == "canceled" {
                    return Err(Error("canceled"));
                }
                return result;
            }
            host::pause("disposal-queued", None);
            run.disposal_ticket = Some(req.ticket.clone());
            let result = storage::dispose(&db, &mut run).map(|()| run.status());
            // Only a failure before durable intent can reject the operation.
            // Thereafter the storage transactions own both receipt transitions.
            if !matches!(run.storage.as_str(), "disposing" | "disposed") {
                db.finish(&req.ticket, &result)?;
            }
            result
        }
        _ => Err(Error("unknown_command")),
    }
}

fn launch(db: &mut Registry, req: &Request) -> Result<Value> {
    let reuse = req.cmd == "relaunch";
    let mut fields = vec![
        "path",
        "build",
        "history",
        "profile",
        "language",
        "offline",
        "loopback_port",
        "synthetic_camera",
        "synthetic_microphone",
        "console_level",
        "capture_announcements",
        "app_rate",
        "initial_url",
    ];
    fields.extend_from_slice(appsim::ToolOptions::KEYS);
    if !reuse {
        fields.push("name");
        if !req.instance.is_empty() {
            return Err(Error("invalid_request"));
        }
    }
    req.fields(&fields)?;
    let prior = db.operation(req)?;
    if prior["state"] != "reserved" {
        return db.admit(req, None)?.ok_or(Error("conflict"));
    }
    let source = Path::new(req.arg("path")?);
    // Validate against the same family the staged copy will use. A relaunch
    // can inherit its profile even when the request carries no profile field.
    let profile = match requested_profile(req)? {
        Some(profile) => profile,
        None if reuse => db.get(req, "owner")?.profile,
        None => appsim::PhoneProfile::default(),
    };
    let manifest = bundle::inspect(source, profile)?;
    if manifest.build != req.arg("build")? {
        return Err(Error("build_changed"));
    }
    if req.args.get("initial_url").is_some() {
        manifest.check_initial_url(req.arg("initial_url")?)?;
    }
    let path = source.canonicalize()?;
    if db.root.starts_with(&path) || path.starts_with(&db.root) {
        return Err(Error("invalid_build"));
    }
    let mut creation = req.clone();
    let mut locks = Vec::new();
    let previous = if reuse {
        let run = closed_source(db, req, &mut locks)?;
        if manifest.build != run.build
            || manifest.bundle != run.bundle
            || manifest.executable != run.executable
        {
            return Err(Error("build_changed"));
        }
        creation.args["name"] = run.name.clone().into();
        Some(run)
    } else {
        None
    };
    let mut run = Instance::new(
        &creation,
        manifest.build,
        manifest.bundle,
        manifest.executable,
    )?;
    if let Some(old) = previous {
        if req.args.get("app_rate").is_none() {
            run.app_rate = old.app_rate;
        }
        if req.args.get("profile").is_none() {
            run.profile = old.profile;
        }
        if req.args.get("language").is_none() {
            run.language = old.language;
        }
        if req.args.get("offline").is_none() {
            run.offline = old.offline;
            run.loopback_port = old.loopback_port;
        }
        if req.args.get("synthetic_camera").is_none() {
            run.synthetic_camera = old.synthetic_camera;
        }
        if req.args.get("synthetic_microphone").is_none() {
            run.synthetic_microphone = old.synthetic_microphone;
        }
        run.instance = old.instance;
        run.revision = old.revision.checked_add(1).ok_or(Error("unsafe_storage"))?;
        run.storage_id = old.storage_id;
        run.home_id = old.home_id;
        run.state_id = old.state_id;
    }
    if let Some(receipt) = db.admit(req, Some(&run))? {
        return Ok(receipt);
    }
    drop(locks);
    host::pause("admitted", None);
    let mut child = Command::new(std::env::current_exe()?);
    child
        .arg("__supervise")
        .process_group(0)
        .env("APPSIM_RUST_ROOT", &db.root)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let started = (|| -> Result<()> {
        let mut child = child.spawn()?;
        wire::write(
            &mut child.stdin.take().unwrap(),
            &json!({
                "instance":run.instance,"generation":run.generation,"path":path,"auth":req.auth,
                "initial_url":req.args.get("initial_url")
            }),
        )?;
        host::pause("launch-reply", Some(child.id()));
        Ok(())
    })();
    if let Err(error) = started {
        let _ = reconcile(db, &run);
        return Err(error);
    }
    // The durable claim is the launch receipt. Readiness is a later observation.
    let result = Ok(run.target());
    db.finish(&req.ticket, &result)?;
    result
}

fn closed_source(db: &Registry, req: &Request, locks: &mut Vec<fs::File>) -> Result<Instance> {
    let source = db.get(req, "owner")?;
    locks.push(registry::lock(&db.root, &source.instance, "owner")?);
    locks.push(registry::lock(&db.root, &source.generation, "parent")?);
    let source = db.get(req, "owner")?;
    if !source.quiescent() || source.storage != "retained" {
        return Err(Error("busy"));
    }
    endpoints::ensure_absent(db, &source)?;
    db.cancel_abandoned_disposals(&source)?;
    source.verify_data(&db.root)?;
    Ok(source)
}

fn clone_instance(db: &mut Registry, req: &Request) -> Result<Value> {
    req.fields(&[
        "name",
        "include_data",
        "include_keychain",
        "include_permissions",
    ])?;
    if req.args["include_data"] != true {
        return Err(Error("denied"));
    }
    let flag = |name: &str| match req.args.get(name) {
        None => Ok(false),
        Some(value) => value.as_bool().ok_or(Error("invalid_request")),
    };
    let keychain = flag("include_keychain")?;
    let permissions = flag("include_permissions")?;
    if db.operation(req)?["state"] != "reserved" {
        return db.admit(req, None)?.ok_or(Error("conflict"));
    }
    // Keep the source locked through the copy. A conflicting name or a
    // duplicate ticket must never allocate locks without a durable record.
    let mut locks = Vec::new();
    let source = closed_source(db, req, &mut locks)?;
    let mut run = Instance::new(
        req,
        source.build.clone(),
        source.bundle.clone(),
        source.executable.clone(),
    )?;
    run.profile = source.profile;
    run.language = source.language;
    run.offline = source.offline;
    run.loopback_port = source.loopback_port;
    run.synthetic_camera = source.synthetic_camera;
    run.synthetic_microphone = source.synthetic_microphone;
    run.stage = "cloning".into();
    if let Some(receipt) = db.admit(req, Some(&run))? {
        return Ok(receipt);
    }
    host::pause("clone-admitted", None);
    locks.push(registry::lock(&db.root, &run.instance, "owner")?);
    locks.push(registry::lock(&db.root, &run.generation, "parent")?);
    // A recovery caller may already have discarded this unfinished attempt.
    // Never recreate data under a retired identity.
    let current = db.load(&run.instance)?;
    if current.generation != run.generation
        || current.revision != run.revision
        || current.stage != "cloning"
    {
        return Err(Error("canceled"));
    }
    let copy = storage::allocate(db, &mut run)
        .and_then(|()| storage::clone_data(db, &source, &run, keychain, permissions));
    if let Err(error) = copy {
        discard_clone(db, &mut run, error)?;
        return Err(error);
    }
    run.stage = "exited".into();
    run.reason = Some("cloned".into());
    run.cleanup = "complete".into();
    run.storage = "retained".into();
    db.save(&mut run)?;
    Ok(run.target())
}

fn discard_clone(db: &Registry, run: &mut Instance, error: Error) -> Result<()> {
    // Do not start removing the failed copy when an unrelated entry
    // occupies the destination. Keep the original reservation for recovery.
    if storage::finish_allocation(db, run)
        .and_then(|()| storage::verify_copy(db, run))
        .is_err()
    {
        run.cleanup = "blocked".into();
        db.save(run)?;
        return Err(Error("cleanup_blocked"));
    }
    db.finish(&run.operation, &Err(error))?;
    run.stage = "exited".into();
    run.reason = Some("clone_failed".into());
    run.cleanup = "complete".into();
    run.storage = "disposing".into();
    db.save(run)?;
    storage::dispose(db, run)
}

pub fn reconcile(db: &Registry, expected: &Instance) -> Result<Value> {
    let _lock = match registry::lock(&db.root, &expected.instance, "owner") {
        Ok(lock) => lock,
        Err(Error("busy")) => {
            let current = db.load(&expected.instance)?;
            if current.generation != expected.generation {
                return Err(Error("stale_generation"));
            }
            let mut status = current.status();
            status["held"] = true.into();
            return Ok(status);
        }
        Err(e) => return Err(e),
    };
    let mut run = db.load(&expected.instance)?;
    if run.generation != expected.generation {
        return Err(Error("stale_generation"));
    }
    let _custody = registry::lock(&db.root, &run.generation, "parent")?;
    if run.stage == "cloning" {
        discard_clone(db, &mut run, Error("canceled"))?;
    }
    if !run.quiescent() {
        // Releasing the terminal record lets a new generation replace this
        // one. No generation-specific cleanup can be deferred past that save.
        let result = confirm_exit(db, &mut run)
            .and_then(|()| storage::finish_allocation(db, &run))
            .and_then(|()| endpoints::remove(db, &run));
        run.health = "unavailable".into();
        if result.is_err() {
            run.cleanup = "blocked".into();
            db.save(&mut run)?;
            return Err(Error("cleanup_blocked"));
        }
        run.reason.get_or_insert_with(|| "supervisor_lost".into());
        run.stage = "exited".into();
        run.storage = "retained".into();
        run.cleanup = "complete".into();
        db.retire(&run)?;
        db.save(&mut run)?;
        host::pause("reconcile-terminal", None);
    } else {
        endpoints::ensure_absent(db, &run)?;
    }
    db.cancel_abandoned_disposals(&run)?;
    if run.storage == "disposing" {
        storage::dispose(db, &mut run)?;
    }
    Ok(run.status())
}

/// The caller has independently acquired the lifetime and parent locks.
/// Only a kernel-checked process token can be used after losing the direct parent.
pub fn confirm_exit(db: &Registry, run: &mut Instance) -> Result<()> {
    if let Some(app) = &run.child
        && app.alive()?
    {
        let base = run.verify_dir(&db.root)?;
        let images = [
            base.join("bin/launcher"),
            base.join("app.app").join(&run.executable),
        ];
        app.stop_orphan(&images)?;
        wait_gone(app)?;
        run.recovery = Some("recorded_child".into());
    }
    match run.gate_lock(&db.root) {
        Ok(_gate) => return Ok(()),
        Err(Error("busy")) if run.awaiting_child() && run.boot == host::boot()? => {}
        Err(error) => return Err(error),
    }

    // Both owners can disappear between spawn and publication. Only a
    // launcher awaiting the one-use release may be recovered this way.
    // The gate is bound to its original vnode before the parent is created.
    let blocked = Error("cleanup_blocked");
    let owner = run.supervisor.as_ref().ok_or(blocked)?;
    let parent = run.parent.as_ref().ok_or(blocked)?;
    if owner.boot != run.boot
        || parent.boot != run.boot
        || parent.alive()?
        || (owner.alive()? && owner.pid != std::process::id() as i32)
    {
        return Err(blocked);
    }
    let base = run.verify_data(&db.root)?;
    let path = db
        .root
        .join("locks")
        .join(format!("{}.gate", run.generation));
    let child = host::gate_holder(owner.pid, &path)?;
    if child.start_us < parent.start_us || child.pid == owner.pid || child.pid == parent.pid {
        return Err(blocked);
    }
    child.stop_verified(&[base.join("bin/launcher")], || {
        if !matches!(run.gate_lock(&db.root), Err(Error("busy")))
            || host::gate_holder(owner.pid, &path)? != child
        {
            return Err(blocked);
        }
        Ok(())
    })?;
    wait_gone(&child)?;
    let _gate = run.gate_lock(&db.root)?;
    run.child = Some(child);
    run.recovery = Some("unpublished_launcher".into());
    Ok(())
}

fn wait_gone(app: &host::Identity) -> Result<()> {
    let end = host::awake() + 2000;
    while app.alive()? {
        if host::awake() >= end {
            return Err(Error("cleanup_blocked"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Ok(())
}

// Storage contention must not prevent closing the authenticated live run.
// The private, single-use peer record carries no authorization material.
fn emergency_stop(req: &Request) -> Result<Value> {
    req.fields(&[])?;
    if !wire::is_hex(&req.generation, 32) {
        return Err(Error("invalid_request"));
    }
    let root = Registry::root()?;
    let file = storage::regular(&root.join(format!("{}.peer", req.generation)))?;
    let supervisor: host::Identity =
        serde_json::from_reader(file.take(512)).map_err(|_| Error("identity_unavailable"))?;
    let mut channel = connect_peer(&root, &supervisor, req, true)?;
    let response: Value = wire::read(&mut channel, 1024)?;
    if let Some(code) = response["error"].as_str() {
        return Err(Error::from_peer(code));
    }
    if response["ok"]["accepted"] != true {
        return Err(Error("disconnected"));
    }
    Ok(json!({"accepted":true, "cleanup":"pending"}))
}

type Channel = BufReader<Timed<UnixStream>>;

fn connect(db: &Registry, run: &Instance, req: &Request) -> Result<Channel> {
    if run.stage == "exited" {
        return Err(Error("not_running"));
    }
    let supervisor = run.supervisor.as_ref().ok_or(Error("not_ready"))?;
    connect_peer(&db.root, supervisor, req, false)
}

fn connect_peer(
    root: &Path,
    supervisor: &host::Identity,
    req: &Request,
    emergency: bool,
) -> Result<Channel> {
    // Relative socket names fit sun_path even under long application support roots.
    // This CLI bridge is single-threaded. The SDK never changes its caller's cwd.
    let previous = std::env::current_dir()?;
    std::env::set_current_dir(root)?;
    let stream = UnixStream::connect(endpoints::socket_name(&req.generation, req.v == 1));
    std::env::set_current_dir(previous)?;
    let stream = stream.map_err(|_| Error("disconnected"))?;
    if emergency {
        supervisor.verify_engine(&stream)?;
    } else {
        supervisor.verify_peer(&stream)?;
    }
    let mut stream = Timed::private(stream)?;
    send_request(&mut stream, req)?;
    Ok(BufReader::new(stream))
}

fn send_request(stream: &mut Timed<UnixStream>, req: &Request) -> Result<()> {
    let start = Instant::now();
    stream.until(Some(start + Duration::from_millis(req.timeout_ms)));
    wire::write(stream, req)?;
    stream.until(Some(start + Duration::from_millis(req.timeout_ms + 750)));
    Ok(())
}

/// Observe EOF without consuming a queued request or response.
pub(super) fn peer_open(stream: &impl AsFd) -> bool {
    let mut byte = 0u8;
    let n = unsafe {
        libc::recv(
            stream.as_fd().as_raw_fd(),
            (&mut byte as *mut u8).cast(),
            1,
            libc::MSG_PEEK | libc::MSG_DONTWAIT,
        )
    };
    n > 0
        || n < 0
            && matches!(
                io::Error::last_os_error().kind(),
                io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
            )
}

fn forward(db: &Registry, run: &Instance, req: &Request) -> Result<Value> {
    exchange(db, run, req, &mut None)
}

fn exchange(
    db: &Registry,
    run: &Instance,
    req: &Request,
    pointer: &mut Option<Channel>,
) -> Result<Value> {
    let mutation = wire::changes_ui(&req.cmd) || req.cmd == "renew";
    let transport_error = |error: Error| match error {
        Error("disconnected" | "deadline" | "io_failed") if mutation => Error("outcome_unknown"),
        _ => error,
    };
    // Reuse only a known live contact. Once a write starts, even a partial
    // one, never reconnect and try the same mutation again.
    let mut channel = if let Some(mut channel) = pointer.take().filter(|c| peer_open(c.get_ref())) {
        send_request(channel.get_mut(), req).map_err(transport_error)?;
        channel
    } else {
        connect(db, run, req).map_err(transport_error)?
    };
    let limit = if req.cmd == "shot" {
        wire::IMAGE_LIMIT * 2
    } else {
        wire::JSON_LIMIT + 1024
    };
    // A lost frame after submission is uncertain. An authenticated rejection
    // from the supervisor can instead prove that the UI never saw the job.
    let response: Value = wire::read(&mut channel, limit).map_err(transport_error)?;
    if req.cmd == "pointer"
        && response["pointer_active"] == true
        && response["error"] != "outcome_unknown"
    {
        *pointer = Some(channel);
    }
    if let Some(error) = response["error"].as_str() {
        return Err(Error::from_peer(error));
    }
    response
        .get("ok")
        .cloned()
        .ok_or_else(|| transport_error(Error("disconnected")))
}

/// One per authenticated CLI control stream. Dropping the stream releases the
/// private socket, including on process death. An operation ticket never
/// grants access to a contact from a different stream.
#[derive(Default)]
pub struct ControlSession {
    pointer: Option<Channel>,
}

impl ControlSession {
    pub fn disconnect(&mut self) {
        self.pointer = None;
    }

    /// While a finger is down, a client can close either half of the public
    /// channel. A blocking read of stdin alone would miss a lost stdout reader.
    pub fn wait_input(&mut self, input: &impl AsFd, output: &impl AsFd) -> Result<()> {
        let Some(channel) = &self.pointer else {
            return Ok(());
        };
        let watch = |fd: std::os::fd::BorrowedFd<'_>, events| libc::pollfd {
            fd: fd.as_raw_fd(),
            events,
            revents: 0,
        };
        let mut fds = [
            watch(input.as_fd(), libc::POLLIN),
            watch(channel.get_ref().as_fd(), libc::POLLIN),
        ];
        let mut writer = watch(output.as_fd(), libc::POLLOUT);
        loop {
            // A pipe writer is usually ready. Including POLLOUT in the
            // blocking poll would spin, and a zero event mask need not
            // register a write filter on kqueue-backed implementations.
            let ready = unsafe { libc::poll(&mut writer, 1, 0) };
            if ready > 0 && writer.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
                return Err(Error("disconnected"));
            }
            let n = if ready < 0 {
                -1
            } else {
                unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as _, 100) }
            };
            if n == 0 {
                continue;
            }
            if n < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error.into());
            }
            if fds[1].revents != 0 {
                // No unsolicited frames are valid while waiting for input.
                self.disconnect();
            }
            return Ok(());
        }
    }

    pub fn execute(&mut self, req: &Request) -> Result<Value> {
        agent::validate(req)?;
        let db = Registry::open()?;
        let run = db.get(req, agent::required_access(&req.cmd))?;
        if run.stage != "running" {
            return Err(Error("not_ready"));
        }
        match req.cmd.as_str() {
            "camera_source" if !run.synthetic_camera => Err(Error("unsupported")),
            "microphone" | "microphone_source" if !run.synthetic_microphone => {
                Err(Error("unsupported"))
            }
            "console" if run.console_level.is_none() => Err(Error("unsupported")),
            "announcements" if !run.capture_announcements => Err(Error("unsupported")),
            cmd if !run.tools.allows(cmd) => Err(Error("unsupported")),
            "settle" => settle(&db, &run, req),
            "pointer" => exchange(&db, &run, req, &mut self.pointer),
            _ => forward(&db, &run, req),
        }
    }
}

#[test]
fn while_pressed_both_public_pipes_and_the_private_link_are_observed() {
    let (channel, remote) = UnixStream::pair().unwrap();
    let mut control = ControlSession {
        pointer: Some(BufReader::new(Timed::private(channel).unwrap())),
    };
    let (input, mut client) = io::pipe().unwrap();
    let (reader, output) = io::pipe().unwrap();
    // Keep input ready throughout so a regression cannot hang this test.
    client.write_all(b"\n").unwrap();
    control.wait_input(&input, &output).unwrap();
    assert!(control.pointer.is_some());
    drop(reader);
    // A parallel fork can briefly hold a duplicate until exec. Keep stdin
    // ready but require a real disconnect on the other pipe within a bound.
    let until = Instant::now() + Duration::from_secs(2);
    loop {
        let observed = control.wait_input(&input, &output);
        if observed.is_err() || Instant::now() >= until {
            assert_eq!(observed, Err(Error("disconnected")));
            break;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(control.pointer.is_some());
    let (_reader, output) = io::pipe().unwrap();
    drop(remote);
    let until = Instant::now() + Duration::from_secs(2);
    while control.pointer.is_some() {
        assert!(Instant::now() < until, "private link stayed open");
        control.wait_input(&input, &output).unwrap();
        if control.pointer.is_some() {
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

// Sampling a complete tree starts a new quiet interval whenever its
// revision changes. Once that interval cannot fit, a later sample cannot
// help. In particular, a last request with just a few milliseconds left
// would turn a timing failure into a truncated accessibility snapshot.
#[derive(Debug, PartialEq)]
enum QuietWindow {
    Stable,
    Wait(u64),
    Timeout,
}

fn quiet_window(since: u64, now: u64, quiet: u64, deadline: u64) -> QuietWindow {
    if now > deadline || deadline.saturating_sub(since) < quiet {
        return QuietWindow::Timeout;
    }
    let gap = quiet.saturating_sub(now.saturating_sub(since));
    if gap == 0 {
        QuietWindow::Stable
    } else {
        QuietWindow::Wait(gap.min(50))
    }
}

#[test]
fn settle_never_requests_a_sample_for_an_impossible_interval() {
    use QuietWindow::*;
    assert_eq!(quiet_window(100, 100, 250, 349), Timeout);
    assert_eq!(quiet_window(100, 100, 250, 350), Wait(50));
    assert_eq!(quiet_window(100, 344, 250, 358), Wait(6));
    assert_eq!(quiet_window(100, 350, 250, 350), Stable);
    assert_eq!(quiet_window(100, 351, 250, 350), Timeout);
    // A change restarts the interval even after nearly reaching it.
    assert_eq!(quiet_window(344, 344, 250, 358), Timeout);
    assert_eq!(quiet_window(10, 18, 50, 3), Timeout);
}

/// A complete, stationary tree must span the entire quiet interval. Sample
/// in the short-lived bridge so the observation never occupies the UI queue.
fn settle(db: &Registry, run: &Instance, req: &Request) -> Result<Value> {
    let quiet = req.args["quiet_ms"]
        .as_u64()
        .ok_or(Error("invalid_request"))?;
    let mut observation = req.clone();
    observation.cmd = "tree".into();
    observation.args = json!({});
    let started = host::continuous();
    let deadline = started + req.timeout_ms;
    let mut since = started;
    let mut last = Value::Null;
    loop {
        let remaining = deadline.saturating_sub(host::continuous());
        if remaining == 0 {
            return Ok(
                json!({"stable":false,"reason":"timeout","elapsed_ms":host::continuous()-started}),
            );
        }
        observation.timeout_ms = remaining;
        let response = forward(db, run, &observation);
        let now = host::continuous();
        let current = match response {
            Err(Error("deadline")) if now >= deadline => {
                return Ok(json!({"stable":false,"reason":"timeout","elapsed_ms":now-started}));
            }
            other => other?,
        };
        if current["partial"] != false {
            return Ok(json!({"stable":false,"reason":"partial","elapsed_ms":now-started}));
        }
        if current["scrolling"] == true || current["transitioning"] == true {
            // Scrollers and controller transitions can absorb input after
            // model frames stop changing. Start on the first idle sample.
            last = Value::Null;
            since = now;
        } else if current["revision"] != last {
            last = current["revision"].clone();
            since = now;
        }
        match quiet_window(since, now, quiet, deadline) {
            QuietWindow::Stable => {
                return Ok(json!({"stable":true,"revision":last,"elapsed_ms":now-started}));
            }
            QuietWindow::Timeout => {
                return Ok(json!({"stable":false,"reason":"timeout","elapsed_ms":now-started}));
            }
            QuietWindow::Wait(ms) => std::thread::sleep(Duration::from_millis(ms)),
        }
    }
}

pub fn open_video(req: &Request) -> Result<(Value, Channel)> {
    agent::validate(req)?;
    let db = Registry::open()?;
    let run = db.get(req, "read")?;
    let mut channel = connect(&db, &run, req)?;
    let header: Value = wire::read(&mut channel, 4096)?;
    if let Some(error) = header["error"].as_str() {
        return Err(Error::from_peer(error));
    }
    if header["ok"]["codec"] != "h264" || header["ok"]["format"] != "annexb" {
        return Err(Error("stream_failed"));
    }
    Ok((header["ok"].clone(), channel))
}

// An idle encoder need not send heartbeat frames. Watch for a reader that
// closed stdout even if no subsequent screen change wakes the encoder.
fn wait_for_video(input: &Channel, output: &impl AsFd) -> Result<()> {
    if !input.buffer().is_empty() {
        return Ok(());
    }
    let mut source = libc::pollfd {
        fd: input.get_ref().as_fd().as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let mut sink = libc::pollfd {
        fd: output.as_fd().as_raw_fd(),
        events: libc::POLLOUT,
        revents: 0,
    };
    loop {
        // Darwin does not report a pipe hangup with events=0. Sample the
        // writable end separately so a healthy pipe cannot cause a busy loop.
        let state = unsafe { libc::poll(&mut sink, 1, 0) };
        if state > 0 && sink.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
            return Err(Error("disconnected"));
        }
        let count = if state < 0 {
            state
        } else {
            unsafe { libc::poll(&mut source, 1, 500) }
        };
        if count > 0 {
            return Ok(());
        }
        if count < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error.into());
        }
    }
}

pub fn relay_video(input: &mut Channel, output: &mut Timed<impl Write + AsFd>) -> Result<()> {
    let mut header = [0; 13];
    let mut frame = Vec::new();
    let mut first = true;
    loop {
        wait_for_video(input, output)?;
        input
            .get_mut()
            .until(Some(Instant::now() + Duration::from_secs(2)));
        wire::read_video_frame(input, &mut header, &mut frame, first)?;
        output.until(Some(Instant::now() + Duration::from_secs(2)));
        output.write_all(&header)?;
        output.write_all(&frame)?;
        output.flush()?;
        first = false;
    }
}
