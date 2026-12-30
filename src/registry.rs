mod clone_log;
pub(crate) use clone_log::CloneLog;

use crate::history;
use crate::host::{self, Identity};
use appsim::wire::{Error, Request, Result, is_hex};
use hmac::{Hmac, Mac};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const LEASE_MS: u64 = 30_000;
const TICKET_MS: u64 = 300_000;
const RETENTION_MS: u64 = 86_400_000;
const BUSY_BUDGET_MS: u64 = 300;

// Several independent supervisors can be committing short receipts at once.
// Long backoff sleeps can miss many available writer slots in succession.
// Retry only SQLite's lock acquisition, never an operation or a UI command.
fn wait_for_writer(attempt: i32) -> bool {
    // SQLite invokes the handler synchronously on the calling thread and
    // starts each new lock episode at attempt zero. Keep concurrent budgets
    // independent without borrowing a connection from inside its callback.
    thread_local! {
        static UNTIL: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    }
    let now = host::continuous();
    if attempt == 0 {
        UNTIL.set(now.saturating_add(BUSY_BUDGET_MS));
    }
    let left = UNTIL.get().saturating_sub(now);
    if left == 0 {
        return false;
    }
    // Stagger writers from different processes without a shared random source.
    let slot = (std::process::id() as u64 * 37 + attempt as u64 * 71) % 1000;
    std::thread::sleep(Duration::from_micros((500 + slot).min(left * 1000)));
    host::continuous() < UNTIL.get()
}

pub fn random_id() -> String {
    appsim::credential()[..32].to_owned()
}

fn hash(input: &str) -> String {
    format!("{:x}", Sha256::digest(input.as_bytes()))
}

fn keyed(secret: &str, input: &[u8]) -> String {
    let mut h = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).unwrap();
    h.update(input);
    format!("{:x}", h.finalize().into_bytes())
}

pub(crate) fn db_error(error: rusqlite::Error) -> Error {
    use rusqlite::ErrorCode::*;
    match error.sqlite_error_code() {
        Some(DatabaseBusy | DatabaseLocked) => Error("busy"),
        Some(ConstraintViolation) => Error("conflict"),
        _ => Error("storage_failed"),
    }
}

pub fn private_dir(path: &Path) -> Result<()> {
    match fs::DirBuilder::new().mode(0o700).create(path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    let info = path.symlink_metadata()?;
    if !info.is_dir() || info.uid() != host::uid() || info.mode() & 0o077 != 0 {
        return Err(Error("unsafe_storage"));
    }
    Ok(())
}

fn check_sqlite_file(path: &Path, transient: bool) -> Result<()> {
    use std::io::ErrorKind;
    for _ in 0..4 {
        let info = match path.symlink_metadata() {
            Ok(info) => info,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        if !info.is_file()
            || info.uid() != host::uid()
            || info.mode() & 0o077 != 0
            || info.nlink() > 1
        {
            return Err(Error("unsafe_storage"));
        }
        if info.nlink() == 1 {
            return Ok(());
        }
        // Another writer can unlink its private rollback journal while
        // lstat is returning the now-unlinked vnode. Recheck the name. No
        // existing file is accepted without all ownership checks above.
        if !transient {
            return Err(Error("unsafe_storage"));
        }
    }
    Err(Error("busy"))
}

fn open_lock(root: &Path, id: &str, kind: &str, create: bool) -> Result<File> {
    if !is_hex(id, 32) {
        return Err(Error("invalid_request"));
    }
    let path = root.join("locks").join(format!("{id}.{kind}"));
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(create)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let info = file.metadata()?;
    if !info.is_file() || info.uid() != host::uid() || info.nlink() != 1 || info.mode() & 0o077 != 0
    {
        return Err(Error("unsafe_storage"));
    }
    Ok(file)
}

fn acquire(file: File) -> Result<File> {
    file.try_lock().map_err(|error| match error {
        fs::TryLockError::WouldBlock => Error("busy"),
        fs::TryLockError::Error(e) => e.into(),
    })?;
    Ok(file)
}

pub fn lock(root: &Path, id: &str, kind: &str) -> Result<File> {
    acquire(open_lock(root, id, kind, true)?)
}

// Lock names are never recycled. Reclaim them only when the corresponding
// immutable tombstone expires, with all relevant locks held, under the same
// short writer transaction that purges its receipt.
fn retire_locks(root: &Path, tx: &Connection, cutoff: u64) -> Result<()> {
    let mut query = tx
        .prepare(
            "SELECT id,generation,1 FROM instances WHERE disposed_at < ?1
        UNION ALL SELECT instance,generation,0 FROM prior_runs WHERE finished_at < ?1 LIMIT 32",
        )
        .map_err(db_error)?;
    let expired = query
        .query_map([cutoff], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, bool>(2)?,
            ))
        })
        .map_err(db_error)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(db_error)?;
    for (id, generation, disposed) in expired {
        let mut names = vec![(&generation, "parent"), (&generation, "gate")];
        if disposed {
            names.push((&id, "owner"));
        }
        let guards = names
            .iter()
            .map(|(key, kind)| lock(root, key, kind))
            .collect::<Result<Vec<_>>>();
        let _guards = match guards {
            Ok(guards) => guards,
            Err(Error("busy")) => continue,
            Err(e) => return Err(e),
        };
        for (key, kind) in names {
            fs::remove_file(root.join("locks").join(format!("{key}.{kind}")))?;
        }
        if disposed {
            tx.execute(
                "DELETE FROM instances WHERE id=?1 AND generation=?2 AND disposed_at < ?3",
                params![id, generation, cutoff],
            )
            .map_err(db_error)?;
        } else {
            history::clear(tx, &generation)?;
            tx.execute(
                "DELETE FROM prior_runs WHERE generation=?1 AND finished_at < ?2",
                params![generation, cutoff],
            )
            .map_err(db_error)?;
        }
    }
    Ok(())
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, Eq, PartialEq)]
pub struct FileId {
    dev: u64,
    ino: u64,
}

impl FileId {
    fn lock(file: &File) -> Result<Self> {
        let info = file.metadata()?;
        Ok(Self {
            dev: info.dev(),
            ino: info.ino(),
        })
    }

    pub fn read(path: &Path) -> Result<Self> {
        let md = path.symlink_metadata()?;
        Self::from_metadata(&md)
    }

    pub fn from_metadata(md: &fs::Metadata) -> Result<Self> {
        if !md.is_dir() || md.uid() != host::uid() || md.mode() & 0o077 != 0 {
            return Err(Error("unsafe_storage"));
        }
        Ok(Self {
            dev: md.dev(),
            ino: md.ino(),
        })
    }
}

// These facts survive the last live connection. A missing observation stays
// absent when an older record is read or a process dies between transitions.
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct Evidence {
    engine_version: Option<String>,
    spawned_ms: Option<u64>,
    channel_ms: Option<u64>,
    interactive_ms: Option<u64>,
    stopping_ms: Option<u64>,
    confirmed_ms: Option<u64>,
    last_stage: Option<String>,
    fidelity: Option<Value>,
}

pub fn fidelity(
    capture_announcements: bool,
    synthetic_microphone: bool,
    profile: appsim::PhoneProfile,
    tools: appsim::ToolOptions,
) -> Value {
    let mut capabilities = json!({"touch":"simulated","tree":"partial","hit_test":"partial","web":"local_partial",
        "double_tap":"simulated","multi_touch":"simulated","pointer":"simulated",
        "type":"focused_field","fill":"focused_field","key":"focused_field",
        "swipe":"simulated","long_press":"simulated","adjust":"simulated",
        "appearance":"simulated","text_size":"simulated","display_setting":"simulated",
        "accessibility_setting":"simulated","location":"simulated",
        "permissions":"simulated","open":"declared_schemes","clipboard":"instance",
        "visual":"phone_traits","runtime":"catalyst",
        "lifecycle":"simulated_notifications","home":"engine_screen","traffic":"partial_totals","keyboard":"simulated",
        "shot":"native","rotation":"simulated","video":"native","flutter":"unverified",
        "coverage_flags":"partial","stability":"tree_only"});
    if capture_announcements {
        capabilities["announcements"] = "partial".into();
    }
    capabilities["background_notification"] = "simulated_fetch".into();
    if synthetic_microphone {
        capabilities["microphone"] = "simulated".into();
    }
    if profile.is_tablet() {
        capabilities["visual"] = "tablet_traits".into();
    }
    tools.fidelity(&mut capabilities);
    capabilities
}

pub fn phone_settings(profile: appsim::PhoneProfile) -> &'static str {
    match profile {
        appsim::PhoneProfile::Phone17Pro => "402,874,62,34,62,20,iPhone18,1/L",
        appsim::PhoneProfile::Phone15Pro => "393,852,59,34,59,20,iPhone16,1/L",
        appsim::PhoneProfile::PhoneCompact => "375,667,20,0,0,0,iPhone99,1/L",
        appsim::PhoneProfile::PhoneLarge => "440,956,62,34,62,20,iPhone99,2/L",
        appsim::PhoneProfile::Pad11 => "834,1194,24,20,0,20,iPad99,1/L",
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Instance {
    #[serde(default, skip_serializing_if = "appsim::ToolOptions::is_empty")]
    pub tools: appsim::ToolOptions,
    #[serde(default)]
    pub language: Option<appsim::Language>,
    #[serde(default)]
    pub profile: appsim::PhoneProfile,
    #[serde(default)]
    pub offline: bool,
    #[serde(default)]
    pub loopback_port: Option<u16>,
    #[serde(default)]
    pub synthetic_camera: bool,
    #[serde(default)]
    pub synthetic_microphone: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub console_level: Option<appsim::ConsoleLevel>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub capture_announcements: bool,
    #[serde(default)]
    pub app_rate: u8,
    pub instance: String,
    pub generation: String,
    pub name: String,
    pub build: String,
    pub bundle: String,
    pub executable: String,
    pub owner: String,
    observer: String,
    driver: String,
    disposal: String,
    pub revision: u64,
    pub stage: String,
    pub storage: String,
    pub storage_id: Option<FileId>,
    #[serde(default)]
    pub home_id: Option<FileId>,
    #[serde(default)]
    pub state_id: Option<FileId>,
    #[serde(default)]
    pub gate_id: Option<FileId>,
    #[serde(default)]
    pub recovery: Option<String>,
    pub cleanup: String,
    pub health: String,
    pub reason: Option<String>,
    pub exit: Option<Value>,
    pub supervisor: Option<Identity>,
    #[serde(default)]
    pub endpoints: crate::endpoints::Bindings,
    pub parent: Option<Identity>,
    pub child: Option<Identity>,
    pub boot: String,
    pub started_ms: u64,
    pub expires_ms: u64,
    pub progress_ms: u64,
    #[serde(default)]
    pub last_probe_ms: Option<u64>,
    pub operation: String,
    #[serde(default)]
    pub disposal_ticket: Option<String>,
    pub history: bool,
    #[serde(default)]
    evidence: Evidence,
}

impl Instance {
    pub fn prepared_bundle_id(&self) -> String {
        format!("{}.appsim-{}", self.bundle, self.instance)
    }

    /// Continuous time from admission through the first interactive probe.
    /// Renewing ownership never extends the startup budget.
    pub fn launch_deadline(&self) -> u64 {
        self.started_ms.saturating_add(120_000)
    }

    pub fn new(
        request: &Request,
        build: String,
        bundle: String,
        executable: String,
    ) -> Result<Self> {
        let name = request.arg("name")?;
        if name.len() > 64
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err(Error("invalid_request"));
        }
        let generation = random_id();
        let grant = |role| hash(&Self::derive(&request.auth, &generation, role));
        let now = host::continuous();
        let offline = match request.args.get("offline") {
            Some(v) => v.as_bool().ok_or(Error("invalid_request"))?,
            None => false,
        };
        let synthetic_input = |key: &str| match request.args.get(key) {
            None | Some(Value::Bool(false)) => Ok(false),
            Some(Value::Bool(true)) => Ok(true),
            _ => Err(Error("invalid_request")),
        };
        let capture_announcements = match request.args.get("capture_announcements") {
            None => false,
            Some(Value::Bool(enabled)) if matches!(request.cmd.as_str(), "launch" | "relaunch") => {
                *enabled
            }
            _ => return Err(Error("invalid_request")),
        };
        let loopback_port = match request.args.get("loopback_port") {
            Some(v) if offline => Some(
                v.as_u64()
                    .and_then(|n| u16::try_from(n).ok())
                    .filter(|&n| n != 0)
                    .ok_or(Error("invalid_request"))?,
            ),
            Some(_) => return Err(Error("invalid_request")),
            None => None,
        };
        let tools = appsim::ToolOptions::from_fields(&request.args)?;
        if !matches!(request.cmd.as_str(), "launch" | "relaunch")
            && appsim::ToolOptions::KEYS
                .iter()
                .any(|key| request.args.get(*key).is_some())
        {
            return Err(Error("invalid_request"));
        }
        Ok(Self {
            tools,
            profile: request
                .args
                .get("profile")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|_| Error("invalid_request"))?
                .unwrap_or_default(),
            offline,
            loopback_port,
            synthetic_camera: synthetic_input("synthetic_camera")?,
            synthetic_microphone: synthetic_input("synthetic_microphone")?,
            console_level: appsim::ConsoleLevel::requested(&request.args)?,
            capture_announcements,
            app_rate: request
                .args
                .get("app_rate")
                .map(appsim::wire::app_rate)
                .transpose()?
                .unwrap_or(0),
            language: request
                .args
                .get("language")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|_| Error("invalid_request"))?,
            instance: random_id(),
            name: name.to_owned(),
            build,
            bundle,
            executable,
            owner: hash(&request.auth),
            observer: grant("observer"),
            driver: grant("driver"),
            disposal: grant("dispose"),
            generation,
            revision: 0,
            stage: "reserved".into(),
            storage: "allocated".into(),
            storage_id: None,
            home_id: None,
            state_id: None,
            gate_id: None,
            recovery: None,
            cleanup: "pending".into(),
            health: "unavailable".into(),
            reason: None,
            exit: None,
            supervisor: None,
            endpoints: Default::default(),
            parent: None,
            child: None,
            boot: host::boot()?.to_owned(),
            started_ms: now,
            expires_ms: now + LEASE_MS,
            progress_ms: now,
            last_probe_ms: None,
            operation: request.ticket.clone(),
            disposal_ticket: None,
            evidence: Evidence {
                engine_version: Some(env!("CARGO_PKG_VERSION").into()),
                last_stage: Some("reserved".into()),
                ..Evidence::default()
            },
            history: match request.args.get("history") {
                Some(v) => v.as_bool().ok_or(Error("invalid_request"))?,
                None => false,
            },
        })
    }

    fn derive(auth: &str, generation: &str, role: &str) -> String {
        keyed(auth, format!("appsim/{generation}/{role}").as_bytes())
    }

    pub fn grant(&self, auth: &str, role: &str) -> Result<String> {
        self.authorize(auth, "owner")?;
        if !matches!(role, "observer" | "driver" | "dispose") {
            return Err(Error("invalid_request"));
        }
        Ok(Self::derive(auth, &self.generation, role))
    }

    pub fn authorize(&self, auth: &str, action: &str) -> Result<()> {
        let caller = hash(auth);
        let allowed = match action {
            "dispose" => caller == self.disposal,
            "read" => caller == self.observer || caller == self.driver || caller == self.owner,
            "drive" => caller == self.driver || caller == self.owner,
            "owner" => caller == self.owner,
            _ => false,
        };
        if allowed {
            Ok(())
        } else {
            Err(Error("denied"))
        }
    }

    pub fn target(&self) -> Value {
        json!({"instance":self.instance,"generation":self.generation})
    }

    /// Record milestones when the monitor sees them, even if it cannot
    /// publish the current state until a later observation or a stop.
    pub fn observe_health(&mut self, health: &str, now: u64) -> bool {
        let probe = matches!(health, "interactive" | "no_surface");
        let refresh = probe
            && self
                .last_probe_ms
                .is_none_or(|last| now.saturating_sub(last) >= 3000);
        if self.health == health && !refresh {
            return false;
        }
        if probe {
            self.last_probe_ms = Some(now);
        }
        if health == "interactive" {
            self.stage = "running".into();
        }
        self.health = health.into();
        self.observe(now);
        true
    }

    fn observe(&mut self, now: u64) {
        let evidence = &mut self.evidence;
        match self.stage.as_str() {
            "stopping" => {
                evidence.stopping_ms.get_or_insert(now);
            }
            "exited" => {
                evidence.confirmed_ms.get_or_insert(now);
            }
            _ => {
                evidence.last_stage = Some(self.stage.clone());
                if self.child.is_some() {
                    evidence.spawned_ms.get_or_insert(now);
                }
                if self.health == "channel_ready" {
                    evidence.channel_ms.get_or_insert(now);
                    evidence.fidelity.get_or_insert_with(|| {
                        fidelity(
                            self.capture_announcements,
                            self.synthetic_microphone,
                            self.profile,
                            self.tools,
                        )
                    });
                }
                if self.health == "interactive" {
                    evidence.interactive_ms.get_or_insert(now);
                }
            }
        }
    }

    fn exit_kind(&self) -> Option<&'static str> {
        let evidence = self.exit.as_ref()?;
        Some(
            if evidence["forced"] == true && evidence["signal"] == libc::SIGKILL {
                "forced"
            } else if evidence["signal"].is_number() {
                "signaled"
            } else if evidence["code"] == 0 {
                "normal"
            } else if evidence["code"].is_number() {
                "nonzero"
            } else {
                "unknown"
            },
        )
    }

    pub fn status(&self) -> Value {
        let evidence = &self.evidence;
        let mut status = json!({
            "instance":self.instance,"generation":self.generation,"name":self.name,
            "profile":self.profile,"offline":self.offline,"loopback_port":self.loopback_port,"language":self.language,
            "synthetic_camera":self.synthetic_camera,
            "synthetic_microphone":self.synthetic_microphone,
            "build":self.build,"bundle":self.bundle,"stage":self.stage,"health":self.health,
            "cleanup":self.cleanup,"storage":self.storage,"reason":self.reason,"exit":self.exit,
            "started_ms":self.started_ms,"expires_ms":self.expires_ms,"progress_ms":self.progress_ms,
            "last_probe_ms":self.last_probe_ms,"operation":self.operation,
            "engine_version":evidence.engine_version,"last_stage":evidence.last_stage,
            "spawned_ms":evidence.spawned_ms,"channel_ms":evidence.channel_ms,
            "interactive_ms":evidence.interactive_ms,"stopping_ms":evidence.stopping_ms,
            "confirmed_ms":evidence.confirmed_ms,"fidelity":evidence.fidelity,
            "exit_kind":self.exit_kind(),"recovery":self.recovery,
            "history":self.history && self.storage != "disposed",
        });
        status["app_rate"] = self.app_rate.into();
        if let Some(level) = self.console_level {
            status["console_level"] = json!(level);
        }
        if self.capture_announcements {
            status["capture_announcements"] = true.into();
        }
        self.tools.advertise(&mut status);
        status
    }

    pub fn bind_gate(&mut self, root: &Path) -> Result<()> {
        let file = lock(root, &self.generation, "gate")?;
        self.gate_id = Some(FileId::lock(&file)?);
        Ok(())
    }

    pub fn gate_lock(&self, root: &Path) -> Result<File> {
        let file = open_lock(root, &self.generation, "gate", self.gate_id.is_none())?;
        if let Some(expected) = self.gate_id
            && FileId::lock(&file)? != expected
        {
            return Err(Error("unsafe_storage"));
        }
        acquire(file)
    }

    pub fn dir(&self, root: &Path) -> PathBuf {
        root.join("instances").join(&self.instance)
    }

    pub fn verify_dir(&self, root: &Path) -> Result<PathBuf> {
        let path = self.dir(root);
        if Some(FileId::read(&path)?) != self.storage_id {
            return Err(Error("unsafe_storage"));
        }
        Ok(path)
    }

    pub fn verify_data(&self, root: &Path) -> Result<PathBuf> {
        let base = self.verify_dir(root)?;
        if Some(FileId::read(&base.join("home"))?) != self.home_id
            || Some(FileId::read(&base.join("state"))?) != self.state_id
        {
            return Err(Error("unsafe_storage"));
        }
        Ok(base)
    }

    pub fn awaiting_child(&self) -> bool {
        self.child.is_none()
            && self.gate_id.is_some()
            && (self.stage == "starting"
                || (self.stage == "stopping"
                    && self.evidence.last_stage.as_deref() == Some("starting")))
    }

    pub fn quiescent(&self) -> bool {
        self.stage == "exited" && self.cleanup == "complete"
    }
}

pub struct Registry {
    pub root: PathBuf,
    db: Connection,
}

// Validate the denormalized indexes against the record before using either
// identity in a path, a lock, an authority check or a process lookup.
const SELECT_RUN: &str = "SELECT id,name,generation,revision,disposed_at,record FROM instances";

fn read_run(row: &rusqlite::Row<'_>) -> rusqlite::Result<Result<Instance>> {
    let id: String = row.get(0)?;
    let name: Option<String> = row.get(1)?;
    let generation: String = row.get(2)?;
    let revision: u64 = row.get(3)?;
    let disposed: Option<u64> = row.get(4)?;
    let raw: String = row.get(5)?;
    let Ok(run) = serde_json::from_str::<Instance>(&raw) else {
        return Ok(Err(Error("unsafe_storage")));
    };
    let removed = run.storage == "disposed";
    let valid = run.instance == id
        && is_hex(&id, 32)
        && run.generation == generation
        && is_hex(&generation, 32)
        && run.revision == revision
        && run.tools.validate(run.offline, run.loopback_port).is_ok()
        && run.loopback_port.is_none_or(|port| run.offline && port > 0)
        && removed == disposed.is_some()
        && name.as_ref() == (!removed).then_some(&run.name)
        && !run.name.is_empty()
        && run.name.len() <= 64
        && run
            .name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        && !run.bundle.is_empty()
        && run
            .bundle
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
        && !run.executable.contains('\0')
        && Path::new(&run.executable).file_name() == Some(run.executable.as_ref())
        && is_hex(&run.operation, 32)
        && is_hex(&run.build, 64)
        && [&run.owner, &run.observer, &run.driver, &run.disposal]
            .iter()
            .all(|v| is_hex(v, 64))
        && (!removed || run.quiescent());
    Ok(if valid {
        Ok(run)
    } else {
        Err(Error("unsafe_storage"))
    })
}

fn load_run(db: &Connection, id: &str) -> Result<Instance> {
    if !is_hex(id, 32) {
        return Err(Error("invalid_request"));
    }
    db.query_row(&format!("{SELECT_RUN} WHERE id=?1"), [id], read_run)
        .optional()
        .map_err(db_error)?
        .ok_or(Error("not_found"))?
}

impl Registry {
    pub fn root() -> Result<PathBuf> {
        let path = match std::env::var_os("APPSIM_RUST_ROOT") {
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(std::env::var_os("HOME").ok_or(Error("unsafe_storage"))?)
                .join("Library/Application Support/appsim-rust"),
        };
        if !path.is_absolute() || path.parent().is_none() {
            return Err(Error("unsafe_storage"));
        }
        private_dir(&path)?;
        Ok(path.canonicalize()?)
    }

    pub fn open() -> Result<Self> {
        let root = Self::root()?;
        for name in ["instances", "locks", "trash"] {
            private_dir(&root.join(name))?;
        }
        let db_path = root.join("registry.sqlite");
        for file in [
            "registry.sqlite",
            "registry.sqlite-journal",
            "registry.sqlite-wal",
            "registry.sqlite-shm",
        ] {
            check_sqlite_file(&root.join(file), file != "registry.sqlite")?;
        }
        let db = Connection::open_with_flags(
            db_path,
            OpenFlags::default() | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .map_err(db_error)?;
        Self::initialize(db, root)
    }

    fn initialize(mut db: Connection, root: PathBuf) -> Result<Self> {
        db.busy_handler(Some(wait_for_writer)).map_err(db_error)?;
        db.execute_batch("PRAGMA synchronous=EXTRA; PRAGMA trusted_schema=OFF;")
            .map_err(db_error)?;
        let version: i64 = db
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .map_err(db_error)?;
        match version {
            0 | 1 => {
                db.execute_batch("BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS instances (
                    id TEXT PRIMARY KEY, name TEXT UNIQUE, generation TEXT NOT NULL,
                    revision INTEGER NOT NULL, record TEXT NOT NULL, disposed_at INTEGER);
                CREATE TABLE IF NOT EXISTS operations (
                    id TEXT PRIMARY KEY, caller TEXT NOT NULL, boot TEXT NOT NULL, expires INTEGER NOT NULL,
                    state TEXT NOT NULL, fingerprint TEXT, target TEXT, generation TEXT,
                    response TEXT, finished_at INTEGER);
                CREATE INDEX IF NOT EXISTS operation_target ON operations(target,generation,state);
                CREATE INDEX IF NOT EXISTS receipt_expiry ON operations(finished_at);
                CREATE INDEX IF NOT EXISTS reservation_expiry ON operations(state,expires);
                CREATE INDEX IF NOT EXISTS disposal_expiry ON instances(disposed_at);")
                    .map_err(db_error)?;
                if version == 1 {
                    let current: i64 = db
                        .query_row("PRAGMA user_version", [], |r| r.get(0))
                        .map_err(db_error)?;
                    if current == 1 {
                        let mut check = db.prepare(SELECT_RUN).map_err(db_error)?;
                        for row in check.query_map([], read_run).map_err(db_error)? {
                            let run = row.map_err(db_error)??;
                            if !run.quiescent() || run.storage == "disposing" {
                                return Err(Error("busy"));
                            }
                        }
                    }
                }
                db.execute_batch(history::SCHEMA).map_err(db_error)?;
                db.execute_batch("PRAGMA user_version=2; COMMIT;")
                    .map_err(db_error)?;
            }
            2 => {}
            _ => return Err(Error("incompatible")),
        }
        Ok(Self { root, db })
    }

    pub fn load(&self, id: &str) -> Result<Instance> {
        load_run(&self.db, id)
    }

    pub fn get(&self, req: &Request, action: &str) -> Result<Instance> {
        let instance = self.load(&req.instance)?;
        if req.generation != instance.generation {
            return Err(Error("stale_generation"));
        }
        instance.authorize(&req.auth, action)?;
        Ok(instance)
    }

    pub fn previous(&self, req: &Request) -> Result<Value> {
        let raw: String = self
            .db
            .query_row(
                "SELECT status FROM prior_runs
            WHERE instance=?1 AND generation=?2 AND owner=?3",
                params![req.instance, req.generation, hash(&req.auth)],
                |r| r.get(0),
            )
            .optional()
            .map_err(db_error)?
            .ok_or(Error("not_found"))?;
        Ok(serde_json::from_str(&raw)?)
    }

    pub fn history(&mut self, req: &Request) -> Result<Value> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(db_error)?;
        let run = load_run(&tx, &req.instance)?;
        if run.generation != req.generation {
            return Err(Error("stale_generation"));
        }
        run.authorize(&req.auth, "owner")?;
        if req.cmd == "clear_history" {
            history::clear(&tx, &run.generation)?;
        }
        let mut result = history::read(&tx, &run.generation, host::wall_ms())?;
        result["enabled"] = (run.history && run.storage != "disposed").into();
        tx.commit().map_err(db_error)?;
        Ok(result)
    }

    pub fn list(&self, auth: &str) -> Result<Value> {
        let mut stmt = self
            .db
            .prepare(&format!(
                "{SELECT_RUN} WHERE name IS NOT NULL ORDER BY name"
            ))
            .map_err(db_error)?;
        let mut rows = stmt.query([]).map_err(db_error)?;
        let mut result = Vec::new();
        while let Some(row) = rows.next().map_err(db_error)? {
            let instance = read_run(row).map_err(db_error)??;
            if instance.authorize(auth, "owner").is_ok() {
                result.push(instance.status());
            }
        }
        Ok(Value::Array(result))
    }

    /// Health is advisory once the exact child has been published. Report
    /// contention to the monitor without occupying its heartbeat loop. This
    /// connection belongs to the monitor, and all lease and ownership writes
    /// must still use the normal bounded writer policy.
    pub fn try_save_health(&mut self, instance: &mut Instance) -> Result<bool> {
        self.db
            .busy_handler(None::<fn(i32) -> bool>)
            .map_err(db_error)?;
        let result = self.save(instance);
        self.db
            .busy_handler(Some(wait_for_writer))
            .map_err(db_error)?;
        match result {
            Ok(()) => Ok(true),
            Err(Error("busy")) => Ok(false),
            Err(e) => Err(e),
        }
    }

    pub fn save(&self, instance: &mut Instance) -> Result<()> {
        let previous = instance.revision;
        instance.revision = previous.checked_add(1).ok_or(Error("unsafe_storage"))?;
        instance.progress_ms = host::continuous();
        instance.observe(instance.progress_ms);
        let result = self.persist(instance, previous);
        if result.is_err() {
            instance.revision = previous;
        }
        result
    }

    fn persist(&self, instance: &Instance, previous: u64) -> Result<()> {
        let disposed = instance.storage == "disposed";
        let tx = self.db.unchecked_transaction().map_err(db_error)?;
        let changed = tx
            .execute(
                "UPDATE instances SET record=?1,revision=?2,name=?3,disposed_at=?4
            WHERE id=?5 AND generation=?6 AND revision=?7",
                params![
                    serde_json::to_string(instance)?,
                    instance.revision,
                    (!disposed).then_some(&instance.name),
                    disposed.then(host::wall_ms),
                    instance.instance,
                    instance.generation,
                    previous,
                ],
            )
            .map_err(db_error)?;
        if changed != 1 {
            return Err(Error("stale_generation"));
        }
        history::add(&tx, instance, host::wall_ms())?;
        clone_log::retire(&tx, instance)?;
        // Persist authorization and end the cancelable interval together.
        // A failed commit must leave both the data and the queued ticket intact.
        if instance.storage == "disposing"
            && let Some(ticket) = &instance.disposal_ticket
        {
            let claimed = tx
                .execute(
                    "UPDATE operations SET state='dispatching'
                 WHERE id=?1 AND target=?2 AND generation=?3 AND caller=?4 AND state='queued'",
                    params![
                        ticket,
                        instance.instance,
                        instance.generation,
                        instance.disposal
                    ],
                )
                .map_err(db_error)?;
            if claimed != 1 {
                return Err(Error("canceled"));
            }
        }
        // Recovery can finish a previous caller's authorized removal. Publish
        // its receipt and release the name in the same transaction.
        if disposed && let Some(ticket) = &instance.disposal_ticket {
            tx.execute(
                "UPDATE operations SET state='complete',response=?1,finished_at=?2
                WHERE id=?3 AND target=?4 AND generation=?5 AND state='dispatching'",
                params![
                    json!({"value":instance.status()}).to_string(),
                    host::wall_ms(),
                    ticket,
                    instance.instance,
                    instance.generation
                ],
            )
            .map_err(db_error)?;
        }
        if instance.reason.as_deref() == Some("cloned") && instance.storage == "retained" {
            tx.execute(
                "UPDATE operations SET state='complete',response=?1,finished_at=?2
                WHERE id=?3 AND target=?4 AND generation=?5 AND state='dispatching'",
                params![
                    json!({"value":instance.target()}).to_string(),
                    host::wall_ms(),
                    instance.operation,
                    instance.instance,
                    instance.generation
                ],
            )
            .map_err(db_error)?;
        }
        tx.commit().map_err(db_error)
    }

    pub fn reserve(&mut self, auth: &str) -> Result<Value> {
        let ticket = random_id();
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(db_error)?;
        let now = host::continuous();
        let cutoff = host::wall_ms().saturating_sub(RETENTION_MS);
        retire_locks(&self.root, &tx, cutoff)?;
        history::maintain(&tx, host::wall_ms())?;
        tx.execute(
            "DELETE FROM operations WHERE finished_at < ?1 OR
            (state='reserved' AND (boot != ?2 OR expires < ?3))",
            params![cutoff, host::boot()?, now],
        )
        .map_err(db_error)?;
        tx.execute(
            "INSERT INTO operations(id,caller,boot,expires,state) VALUES (?1,?2,?3,?4,'reserved')",
            params![ticket, hash(auth), host::boot()?, now + TICKET_MS],
        )
        .map_err(db_error)?;
        tx.commit().map_err(db_error)?;
        Ok(json!({"ticket":ticket,"ttl_ms":TICKET_MS}))
    }

    /// A short transaction claims the ticket, and (for a launch) the name and
    /// the entire attempt. Only the first submitter receives None.
    pub fn admit(
        &mut self,
        req: &Request,
        new_instance: Option<&Instance>,
    ) -> Result<Option<Value>> {
        if !is_hex(&req.ticket, 32) {
            return Err(Error("invalid_request"));
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(db_error)?;
        let caller = hash(&req.auth);
        let fingerprint = keyed(
            &req.auth,
            &serde_json::to_vec(&(req.v, &req.cmd, &req.instance, &req.generation, &req.args))?,
        );
        let (boot, expires, previous, state): (String, u64, Option<String>, String) = tx
            .query_row(
                "SELECT boot,expires,fingerprint,state FROM operations WHERE id=?1 AND caller=?2",
                params![req.ticket, caller],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(db_error)?
            .ok_or(Error("expired"))?;
        if let Some(previous) = previous {
            if previous != fingerprint {
                return Err(Error("conflict"));
            }
            drop(tx);
            return self.operation(req).map(Some);
        }
        if state == "canceled" {
            return Err(Error("canceled"));
        }
        if state != "reserved" || boot != host::boot()? || host::continuous() >= expires {
            return Err(Error("expired"));
        }
        let (target, generation) = if let Some(run) = new_instance {
            if req.cmd == "relaunch" {
                let old = load_run(&tx, &run.instance)?;
                if old.generation != req.generation {
                    return Err(Error("stale_generation"));
                }
                tx.execute(
                    "INSERT INTO prior_runs VALUES (?1,?2,?3,?4,?5)",
                    params![
                        old.generation,
                        old.instance,
                        old.owner,
                        old.status().to_string(),
                        host::wall_ms()
                    ],
                )
                .map_err(db_error)?;
                history::clear(&tx, &old.generation)?;
                let count = tx
                    .execute(
                        "UPDATE instances SET generation=?1,revision=?2,record=?3
                    WHERE id=?4 AND generation=?5 AND revision=?6 AND name IS NOT NULL",
                        params![
                            run.generation,
                            run.revision,
                            serde_json::to_string(run)?,
                            req.instance,
                            req.generation,
                            run.revision - 1
                        ],
                    )
                    .map_err(db_error)?;
                if count != 1 {
                    return Err(Error("stale_generation"));
                }
            } else {
                tx.execute("INSERT INTO instances(id,name,generation,revision,record) VALUES (?1,?2,?3,?4,?5)",
                    params![run.instance,run.name,run.generation,run.revision,serde_json::to_string(run)?])
                    .map_err(db_error)?;
            }
            if run.stage == "cloning" {
                clone_log::prepare(&tx)?;
            }
            history::add(&tx, run, host::wall_ms())?;
            (&run.instance, &run.generation)
        } else {
            (&req.instance, &req.generation)
        };
        tx.execute(
            "UPDATE operations SET fingerprint=?1,state=?2,target=?3,generation=?4 WHERE id=?5",
            params![
                fingerprint,
                if new_instance.is_some() {
                    "dispatching"
                } else {
                    "queued"
                },
                target,
                generation,
                req.ticket
            ],
        )
        .map_err(db_error)?;
        host::pause("before-commit", None);
        tx.commit().map_err(db_error)?;
        Ok(None)
    }

    pub fn dispatch(&self, ticket: &str) -> Result<()> {
        let count = self
            .db
            .execute(
                "UPDATE operations SET state='dispatching' WHERE id=?1 AND state='queued'",
                [ticket],
            )
            .map_err(db_error)?;
        if count != 1 {
            return Err(Error("canceled"));
        }
        Ok(())
    }

    pub fn finish(&self, ticket: &str, result: &Result<Value>) -> Result<()> {
        let (state, response) = match result {
            Ok(value) => ("complete", json!({"value": value})),
            Err(Error("outcome_unknown")) => ("unknown", json!({"error":"outcome_unknown"})),
            Err(e) => ("rejected", json!({"error":e.0})),
        };
        self.db
            .execute(
                "UPDATE operations SET state=?1,response=?2,finished_at=?3 WHERE id=?4
            AND state IN ('queued','dispatching')",
                params![
                    state,
                    serde_json::to_string(&response)?,
                    host::wall_ms(),
                    ticket
                ],
            )
            .map_err(db_error)?;
        Ok(())
    }

    pub fn operation(&self, req: &Request) -> Result<Value> {
        if !is_hex(&req.ticket, 32) {
            return Err(Error("invalid_request"));
        }
        let caller = hash(&req.auth);
        if req.cmd == "cancel" {
            // Acquire the writer before sampling the clock. Waiting for an
            // unrelated writer can consume the last of a reservation's TTL.
            // Admission already consumed the TTL for work in the queue.
            let tx = rusqlite::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)
                .map_err(db_error)?;
            tx.execute(
                "UPDATE operations SET state='canceled',finished_at=?1
                 WHERE id=?2 AND caller=?3
                 AND (state='queued' OR (state='reserved' AND boot=?4 AND expires>?5))",
                params![
                    host::wall_ms(),
                    req.ticket,
                    caller,
                    host::boot()?,
                    host::continuous()
                ],
            )
            .map_err(db_error)?;
            tx.commit().map_err(db_error)?;
        }
        let mut stmt = self
            .db
            .prepare(
                "SELECT state,target,generation,response,boot,expires FROM operations
            WHERE id=?1 AND caller=?2",
            )
            .map_err(db_error)?;
        let mut rows = stmt.query(params![req.ticket, caller]).map_err(db_error)?;
        let row = rows.next().map_err(db_error)?.ok_or(Error("expired"))?;
        let state: String = row.get(0).map_err(db_error)?;
        if state == "reserved" {
            let boot: String = row.get(4).map_err(db_error)?;
            let expiry: u64 = row.get(5).map_err(db_error)?;
            if boot != host::boot()? || expiry <= host::continuous() {
                return Err(Error("expired"));
            }
        }
        let target: Option<String> = row.get(1).map_err(db_error)?;
        let generation: Option<String> = row.get(2).map_err(db_error)?;
        let response: Option<String> = row.get(3).map_err(db_error)?;
        let mut result = json!({"state":state,"instance":target,"generation":generation});
        if let Some(raw) = response {
            result["result"] = serde_json::from_str(&raw)?;
        }
        Ok(result)
    }

    /// Both lifecycle locks are held. A disposer that vanished before
    /// commit cannot still move data or later dispatch an abandoned request.
    pub fn cancel_abandoned_disposals(&self, run: &Instance) -> Result<()> {
        if !run.quiescent() {
            return Err(Error("busy"));
        }
        let key = params![run.instance, run.generation, run.disposal];
        // Keep read-only reconciliation available under an unrelated writer.
        let pending: bool = self
            .db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM operations
             WHERE target=?1 AND generation=?2 AND caller=?3 AND state='queued')",
                key,
                |row| row.get(0),
            )
            .map_err(db_error)?;
        if pending {
            self.db
                .execute(
                    "UPDATE operations SET state='canceled',finished_at=?4
                 WHERE target=?1 AND generation=?2 AND caller=?3 AND state='queued'",
                    params![run.instance, run.generation, run.disposal, host::wall_ms()],
                )
                .map_err(db_error)?;
        }
        Ok(())
    }

    pub fn retire(&self, run: &Instance) -> Result<()> {
        self.db
            .execute(
                "UPDATE operations SET state=CASE state WHEN 'queued' THEN 'canceled'
            ELSE 'unknown' END, finished_at=?1 WHERE target=?2 AND generation=?3 AND state IN
            ('queued','dispatching')",
                params![host::wall_ms(), run.instance, run.generation],
            )
            .map_err(db_error)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reserved_run(db: &mut Registry) -> (Request, Instance) {
        let auth = appsim::credential();
        let reserved = db.reserve(&auth).unwrap();
        let req: Request = serde_json::from_value(json!({
            "v":1, "id":"test","cmd":"launch","auth":auth,
            "args":{"name":"counter"}, "ticket":reserved["ticket"]
        }))
        .unwrap();
        let run = Instance::new(
            &req,
            "a".repeat(64),
            "org.example.test".into(),
            "Counter".into(),
        )
        .unwrap();
        (req, run)
    }

    #[test]
    fn announcement_capture_is_explicit_for_each_generation() {
        let mut req: Request = serde_json::from_value(json!({
            "v":1,"id":"test","cmd":"launch","auth":appsim::credential(),"args":{"name":"sample"}
        }))
        .unwrap();
        let parse = |req: &Request| {
            Instance::new(
                req,
                "b".repeat(64),
                "org.example.test".into(),
                "Sample".into(),
            )
        };
        let legacy = json!(parse(&req).unwrap());
        assert!(legacy.get("capture_announcements").is_none());
        let old: Instance = serde_json::from_value(legacy).unwrap();
        assert!(!old.capture_announcements);
        assert!(old.status().get("capture_announcements").is_none());
        for cmd in ["launch", "relaunch"] {
            req.cmd = cmd.into();
            for bad in [Value::Null, json!(1), json!("true"), json!({})] {
                req.args["capture_announcements"] = bad;
                assert!(matches!(parse(&req), Err(Error("invalid_request"))));
            }
            for enabled in [false, true] {
                req.args["capture_announcements"] = enabled.into();
                let mut run = parse(&req).unwrap();
                assert_eq!(run.capture_announcements, enabled);
                run.observe_health("channel_ready", host::continuous());
                let status = run.status();
                assert_eq!(
                    status.get("capture_announcements"),
                    enabled.then_some(&Value::Bool(true))
                );
                assert_eq!(
                    status["fidelity"]
                        .get("announcements")
                        .and_then(Value::as_str),
                    enabled.then_some("partial")
                );
            }
        }
        req.cmd = "clone".into();
        assert!(matches!(parse(&req), Err(Error("invalid_request"))));
        req.args
            .as_object_mut()
            .unwrap()
            .remove("capture_announcements");
        for cmd in ["clone", "relaunch"] {
            req.cmd = cmd.into();
            assert!(!parse(&req).unwrap().capture_announcements);
        }
    }

    #[test]
    fn console_requires_an_explicit_threshold_for_each_new_generation() {
        let mut request: Request = serde_json::from_value(json!({
            "v":1,"id":"test","cmd":"launch","auth":appsim::credential(),"args":{"name":"sample"}
        }))
        .unwrap();
        let parse = |req: &Request| {
            Instance::new(
                req,
                "b".repeat(64),
                "org.example.test".into(),
                "Sample".into(),
            )
        };
        let legacy = json!(parse(&request).unwrap());
        assert!(legacy.get("console_level").is_none());
        assert_eq!(
            serde_json::from_value::<Instance>(legacy)
                .unwrap()
                .console_level,
            None
        );
        for bad in [
            json!(true),
            json!(null),
            json!("INFO"),
            json!({"debug":null}),
        ] {
            request.args["console_level"] = bad;
            assert!(matches!(parse(&request), Err(Error("invalid_request"))));
        }
        request.args["console_level"] = "warning".into();
        let first = parse(&request).unwrap();
        assert_eq!(first.status()["console_level"], "warning");
        request
            .args
            .as_object_mut()
            .unwrap()
            .remove("console_level");
        for cmd in ["relaunch", "clone"] {
            request.cmd = cmd.into();
            let next = parse(&request).unwrap();
            assert_ne!(next.generation, first.generation);
            assert_eq!(next.console_level, None);
            assert!(next.status().get("console_level").is_none());
        }
    }

    #[test]
    fn synthetic_microphone_is_off_by_default_and_only_advertised_after_opt_in() {
        let mut req: Request = serde_json::from_value(json!({
            "v":1,"id":"test","cmd":"launch","auth":appsim::credential(),"args":{"name":"sample"}
        }))
        .unwrap();
        let parse = |request: &Request| {
            Instance::new(
                request,
                "a".repeat(64),
                "org.example.test".into(),
                "Sample".into(),
            )
        };
        let mut legacy = json!(parse(&req).unwrap());
        legacy
            .as_object_mut()
            .unwrap()
            .remove("synthetic_microphone");
        let mut old: Instance = serde_json::from_value(legacy).unwrap();
        assert!(!old.synthetic_microphone);
        old.observe_health("channel_ready", host::continuous());
        assert!(old.status()["fidelity"].get("microphone").is_none());
        for cmd in ["launch", "relaunch"] {
            req.cmd = cmd.into();
            req.args = json!({"name":"sample","synthetic_microphone":true});
            assert!(parse(&req).unwrap().synthetic_microphone);
            req.args["offline"] = false.into();
            assert!(parse(&req).unwrap().synthetic_microphone);
            req.args["offline"] = true.into();
            req.args["synthetic_camera"] = true.into();
            for bad in [json!(null), json!(1), json!("true"), json!({})] {
                req.args["synthetic_microphone"] = bad;
                assert!(matches!(parse(&req), Err(Error("invalid_request"))));
            }
            for enabled in [false, true] {
                req.args["synthetic_microphone"] = enabled.into();
                let mut run = parse(&req).unwrap();
                assert!(run.synthetic_camera);
                run.observe_health("channel_ready", host::continuous());
                let status = run.status();
                assert_eq!(status["synthetic_microphone"], enabled);
                assert_eq!(
                    status["fidelity"]["microphone"].as_str(),
                    enabled.then_some("simulated")
                );
            }
        }
    }

    #[test]
    fn synthetic_camera_is_off_in_legacy_records_and_requires_opt_in() {
        let mut request: Request = serde_json::from_value(json!({
            "v":1,"id":"test","cmd":"launch","auth":appsim::credential(),"args":{"name":"sample"}
        }))
        .unwrap();
        let parse = |req: &Request| {
            Instance::new(
                req,
                "a".repeat(64),
                "org.example.test".into(),
                "Sample".into(),
            )
        };
        let mut legacy = json!(parse(&request).unwrap());
        legacy.as_object_mut().unwrap().remove("synthetic_camera");
        assert!(
            !serde_json::from_value::<Instance>(legacy)
                .unwrap()
                .synthetic_camera
        );
        request.args["synthetic_camera"] = true.into();
        assert!(parse(&request).unwrap().synthetic_camera);
        request.args["offline"] = false.into();
        assert!(parse(&request).unwrap().synthetic_camera);
        request.args["offline"] = true.into();
        assert_eq!(parse(&request).unwrap().status()["synthetic_camera"], true);
        for bad in [json!(null), json!(1), json!("true")] {
            request.args["synthetic_camera"] = bad;
            assert!(matches!(parse(&request), Err(Error("invalid_request"))));
        }
    }

    #[test]
    fn stop_before_health_retry_keeps_the_observed_milestones() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("registry.sqlite");
        let mut db =
            Registry::initialize(Connection::open(&path).unwrap(), tmp.path().to_owned()).unwrap();
        let (req, mut run) = reserved_run(&mut db);
        db.admit(&req, Some(&run)).unwrap();
        run.stage = "starting".into();
        db.save(&mut run).unwrap();

        // Delay only the publication. A first usable surface and a stop
        // can both arrive before the next scheduled health write.
        let writer = Connection::open(path).unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let channel = host::continuous();
        assert!(run.observe_health("channel_ready", channel));
        assert!(!db.try_save_health(&mut run).unwrap());
        let probe = host::continuous();
        assert!(run.observe_health("interactive", probe));
        assert!(!run.observe_health("interactive", probe));
        assert_eq!(db.load(&run.instance).unwrap().health, "unavailable");
        writer.execute_batch("ROLLBACK").unwrap();
        run.stage = "stopping".into();
        db.save(&mut run).unwrap();

        let saved = db.load(&run.instance).unwrap();
        assert_eq!(saved.revision, 2);
        assert_eq!(saved.evidence.last_stage.as_deref(), Some("running"));
        assert_eq!(saved.evidence.channel_ms, Some(channel));
        assert_eq!(saved.evidence.interactive_ms, Some(probe));
        assert_eq!(saved.last_probe_ms, Some(probe));
        assert!(saved.evidence.stopping_ms.unwrap() >= probe);
    }

    #[test]
    fn full_database_rolls_back_claim_and_preserves_unfinished_intent() {
        // Exercise SQLite's real SQLITE_FULL path without filling the host
        // volume or changing the settings of any persistent database.
        let tmp = tempfile::tempdir().unwrap();
        let mut db =
            Registry::initialize(Connection::open_in_memory().unwrap(), tmp.path().to_owned())
                .unwrap();
        let (req, run) = reserved_run(&mut db);
        db.db
            .execute_batch(
                "CREATE TABLE scratch(data BLOB);
            CREATE TRIGGER quota AFTER INSERT ON instances
            BEGIN INSERT INTO scratch VALUES(zeroblob(1048576)); END;",
            )
            .unwrap();
        let pages: i64 = db
            .db
            .query_row("PRAGMA page_count", [], |row| row.get(0))
            .unwrap();
        db.db
            .execute_batch(&format!("PRAGMA max_page_count={pages}"))
            .unwrap();
        assert_eq!(db.admit(&req, Some(&run)), Err(Error("storage_failed")));
        assert_eq!(db.operation(&req).unwrap()["state"], "reserved");
        assert_eq!(db.list(&req.auth).unwrap(), json!([]));
        db.db.execute_batch("DROP TRIGGER quota").unwrap();
        assert!(db.admit(&req, Some(&run)).unwrap().is_none());
        let result = Ok(json!({"value":"x".repeat(1048576)}));
        assert_eq!(
            db.finish(&req.ticket, &result),
            Err(Error("storage_failed"))
        );
        let prior = db.admit(&req, Some(&run)).unwrap().unwrap();
        assert_eq!(prior["state"], "dispatching");
        assert_eq!(prior["generation"], run.generation);
        db.retire(&run).unwrap();
        assert_eq!(db.operation(&req).unwrap()["state"], "unknown");
    }
}
