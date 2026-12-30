//! A client for the documented appsim executable. No access to engine state is required.
mod adjustment;
pub mod audio_output;
pub mod biometrics;
pub mod bluetooth;
pub mod data_client;
mod diagnostic_report;
pub mod diagnostics;
pub use diagnostic_report::{DiagnosticReport, ExitAssessment, TerminationReason};
pub mod metro;
pub mod motion;
pub mod network_flows;
pub mod reader;
pub mod regional_clock;
pub mod sample_libraries;
pub mod tools;
pub mod user_notifications;
pub use biometrics::{BiometricOutcome, BiometricSensor, Biometrics};
pub use bluetooth::{Bluetooth, BluetoothState};
pub use motion::Motion;
pub use regional_clock::RegionalClock;
pub use sample_libraries::SampleLibraries;
pub use tools::ToolOptions;
mod announcements;
mod camera;
mod console;
mod device;
mod display;
mod hit_test;
mod microphone;
mod notification;
mod observations;
mod stable_capture;
mod target_wait;
mod video;
pub use adjustment::Adjustment;
pub use announcements::{Announcement, AnnouncementPage};
pub use camera::{Camera, CameraPosition};
pub use console::{ConsoleEntry, ConsoleEvent, ConsoleLevel, ConsolePage, ConsoleSource};
pub use device::{
    AppState, Appearance, Clipboard, Contact, EditKey, HostState, Language, LaunchOptions,
    Lifecycle, Look, Orientation, Permission, PermissionState, Permissions, PhoneProfile,
    PointerPhase, SafeArea, StatusBarStyle, Surface, TextSize, Traffic, VisualTraits, pointer_id,
};
pub use display::{
    AccessibilitySetting, AccessibilitySettingState, AccessibilitySettings, DisplaySetting,
    DisplaySettingState, DisplaySettings, SettingValue,
};
pub use hit_test::{Hit, HitTest};
pub use microphone::{Microphone, MicrophoneSource};
pub use notification::{NotificationResult, NotificationStatus};
pub use observations::TreeUpdate;
pub use target_wait::ReadyTarget;
pub use video::{StreamState, StreamStatus, VideoFrame, VideoInfo, VideoStream};
#[doc(hidden)]
pub mod transport;
pub mod wire;

use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};
use transport::Timed;
use wire::Request;

pub fn credential() -> String {
    let mut bytes = [0_u8; 32];
    // The platform CSPRNG fills the entire caller-owned buffer.
    unsafe { libc::arc4random_buf(bytes.as_mut_ptr().cast(), bytes.len()) };
    bytes.iter().map(|x| format!("{x:02x}")).collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClientError(pub String);

impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for ClientError {}
impl From<wire::Error> for ClientError {
    fn from(e: wire::Error) -> Self {
        Self(e.0.to_owned())
    }
}
pub type Result<T> = std::result::Result<T, ClientError>;

fn malformed() -> ClientError {
    ClientError("invalid_response".into())
}

fn decode<T: DeserializeOwned>(value: Value) -> Result<T> {
    serde_json::from_value(value).map_err(|_| malformed())
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Target {
    pub instance: String,
    pub generation: String,
}

#[derive(Debug, Deserialize)]
pub struct Inspection {
    pub build: String,
    pub bundle: String,
    pub architecture: String,
    pub platform: String,
    /// Supported axes in launch order. Older engines may not report this.
    pub orientations: Option<Vec<String>>,
    /// A scene manifest and at least one eligible custom scheme were found.
    pub supports_initial_url: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct Status {
    /// Additional tools that were requested for this generation.
    #[serde(flatten)]
    pub tools: ToolOptions,
    #[serde(flatten)]
    pub target: Target,
    pub stage: String,
    pub health: String,
    pub cleanup: String,
    /// A reconciliation observed another lifecycle owner. Ordinary status
    /// reads do not test ownership and leave this hint false.
    #[serde(default)]
    pub held: bool,
    pub storage: String,
    pub build: String,
    pub history: bool,
    pub reason: Option<String>,
    pub exit: Option<Value>,
    pub expires_ms: u64,
    pub engine_version: Option<String>,
    pub last_stage: Option<String>,
    pub exit_kind: Option<String>,
    pub recovery: Option<String>,
    pub fidelity: Option<Value>,
    pub profile: Option<String>,
    pub language: Option<Language>,
    pub offline: Option<bool>,
    pub loopback_port: Option<u16>,
    /// Omitted by engines that predate synthetic camera support.
    pub synthetic_camera: Option<bool>,
    /// Omitted by engines that predate synthetic microphone support.
    pub synthetic_microphone: Option<bool>,
    /// The capture threshold requested for this generation only.
    pub console_level: Option<ConsoleLevel>,
    /// Absent for legacy engines and generations without announcement capture.
    #[serde(default)]
    pub capture_announcements: Option<bool>,
    pub app_rate: Option<u8>,
    pub started_ms: Option<u64>,
    pub spawned_ms: Option<u64>,
    pub channel_ms: Option<u64>,
    pub interactive_ms: Option<u64>,
    pub stopping_ms: Option<u64>,
    pub confirmed_ms: Option<u64>,
    pub last_probe_ms: Option<u64>,
    pub progress_ms: Option<u64>,
    #[serde(default)]
    pub reconcile_required: bool,
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum OperationState {
    Reserved,
    Queued,
    Dispatching,
    Complete,
    Canceled,
    Rejected,
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Deserialize)]
pub struct Operation {
    pub state: OperationState,
    pub instance: Option<String>,
    pub generation: Option<String>,
    pub result: Option<Value>,
}

impl Operation {
    pub fn target(&self) -> Option<Target> {
        let instance = self.instance.as_ref()?;
        let generation = self.generation.as_ref()?;
        if !wire::is_hex(instance, 32) || !wire::is_hex(generation, 32) {
            return None;
        }
        Some(Target {
            instance: instance.clone(),
            generation: generation.clone(),
        })
    }
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
pub enum Submission<T> {
    Prior(Operation),
    New(T),
}

#[derive(Debug, Deserialize)]
pub struct Dispatch {
    /// State immediately after input on the engine Home screen.
    pub app_state: Option<AppState>,
    pub dispatched: bool,
    pub sequence: u64,
}
#[derive(Debug, Deserialize)]
pub struct Lease {
    pub expires_ms: u64,
}

#[derive(Debug, Serialize, Default)]
pub struct CloneOptions {
    pub include_data: bool,
    pub include_keychain: bool,
    pub include_permissions: bool,
}

#[derive(Debug, Deserialize)]
pub struct Geometry {
    pub width: f64,
    pub height: f64,
    pub revision: u64,
}

impl Geometry {
    fn valid(&self) -> bool {
        [self.width, self.height]
            .into_iter()
            .all(|n| n > 0.0 && n <= 65536.0)
    }

    fn check_point(&self, x: f64, y: f64) -> Result<()> {
        if self.valid() && (0.0..self.width).contains(&x) && (0.0..self.height).contains(&y) {
            Ok(())
        } else {
            Err(ClientError("outside_surface".into()))
        }
    }
}

/// Geometry and bytes from the same capture. Check the revision against
/// the tree before interpreting a pixel at a coordinate from that tree.
pub struct Capture {
    pub geometry: Geometry,
    /// Pixels per logical point in this PNG, independent of the display scale.
    pub scale: u8,
    pub png: Vec<u8>,
}

impl std::fmt::Debug for Capture {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Capture")
            .field("geometry", &self.geometry)
            .field("scale", &self.scale)
            .field("length", &self.png.len())
            .finish_non_exhaustive()
    }
}

impl Capture {
    fn decode(value: Value, requested: Option<u8>) -> Result<Self> {
        let geometry: Geometry = decode(value["geometry"].clone())?;
        // The original one-pixel-per-point protocol omitted this field.
        let scale: u8 = match value.get("scale") {
            Some(value) => decode(value.clone())?,
            None if requested.is_none() => 1,
            None => return Err(malformed()),
        };
        let encoded = value["data"].as_str().ok_or_else(malformed)?;
        if !geometry.valid()
            || scale != requested.unwrap_or(1)
            || encoded.len() > wire::IMAGE_LIMIT.div_ceil(3) * 4
        {
            return Err(malformed());
        }
        let png = STANDARD.decode(encoded).map_err(|_| malformed())?;
        let pixels = |points: f64| ((points * f64::from(scale)).round() as u32).to_be_bytes();
        if png.len() > wire::IMAGE_LIMIT
            || value["length"] != png.len()
            || value["sha256"] != format!("{:x}", Sha256::digest(&png))
            || png.len() < 33
            || !png.starts_with(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR")
            || png[16..20] != pixels(geometry.width)
            || png[20..24] != pixels(geometry.height)
        {
            return Err(malformed());
        }
        Ok(Self {
            geometry,
            scale,
            png,
        })
    }
}

#[derive(Deserialize)]
pub struct Tree {
    pub geometry: Geometry,
    /// May contain sensitive text and transient adjustment tokens. Use only
    /// for this observation and never persist a token as an element ID.
    pub nodes: Vec<Value>,
    pub revision: String,
    pub partial: bool,
    /// A visible native scroll view is active. Older peers omit this flag.
    /// Check a node's own scrolling flag when waiting on a fixed sibling.
    #[serde(default)]
    pub scrolling: bool,
    /// Presentation or navigation is in progress. No target on this surface
    /// is considered stable until the transition finishes.
    #[serde(default)]
    pub transitioning: bool,
}

impl std::fmt::Debug for Tree {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Tree")
            .field("geometry", &self.geometry)
            .field("node_count", &self.nodes.len())
            .field("revision", &self.revision)
            .field("partial", &self.partial)
            .field("scrolling", &self.scrolling)
            .field("transitioning", &self.transitioning)
            .finish_non_exhaustive()
    }
}

#[derive(Clone)]
pub struct Client {
    executable: PathBuf,
    auth: String,
    root: Option<PathBuf>,
}

impl Client {
    pub fn new(executable: impl Into<PathBuf>, auth: String) -> Self {
        Self {
            executable: executable.into(),
            auth,
            root: None,
        }
    }

    /// Select an isolated engine root without changing this process's
    /// environment. The SDK never opens the root or its contents.
    pub fn with_root(mut self, root: impl Into<PathBuf>) -> Self {
        self.root = Some(root.into());
        self
    }

    fn request(&self, target: Option<&Target>, cmd: &str, ticket: &str, args: Value) -> Request {
        Request {
            v: 1,
            id: credential()[..16].to_owned(),
            cmd: cmd.into(),
            auth: self.auth.clone(),
            instance: target.map(|t| t.instance.clone()).unwrap_or_default(),
            generation: target.map(|t| t.generation.clone()).unwrap_or_default(),
            ticket: ticket.into(),
            timeout_ms: wire::MAX_TIMEOUT,
            args,
        }
    }

    /// Make one management call. A transport error after a mutation requires an
    /// operation query with its original ticket. The SDK never resubmits input.
    pub fn manage(
        &self,
        target: Option<&Target>,
        cmd: &str,
        ticket: &str,
        args: Value,
    ) -> Result<Value> {
        let request = self.request(target, cmd, ticket, args);
        let mut process = Pipe::open(self, "request")?;
        let result = process.exchange(&request)?;
        process.finish()?;
        Ok(result)
    }

    pub fn inspect(&self, path: &Path) -> Result<Inspection> {
        self.inspect_with_profile(path, None)
    }

    /// Check the bundle declarations for the selected device family.
    pub fn inspect_profile(&self, path: &Path, profile: PhoneProfile) -> Result<Inspection> {
        self.inspect_with_profile(path, Some(profile))
    }

    fn inspect_with_profile(
        &self,
        path: &Path,
        profile: Option<PhoneProfile>,
    ) -> Result<Inspection> {
        let path = path
            .to_str()
            .ok_or_else(|| ClientError("invalid_request".into()))?;
        let mut args = json!({"path":path});
        if let Some(profile) = profile {
            args["profile"] = json!(profile);
        }
        let inspection: Inspection = decode(self.manage(None, "inspect", "", args)?)?;
        if !wire::is_hex(&inspection.build, 64) || inspection.bundle.is_empty() {
            return Err(malformed());
        }
        Ok(inspection)
    }

    pub fn reserve(&self) -> Result<String> {
        let value = self.manage(None, "reserve", "", json!({}))?;
        let ticket: String = decode(value["ticket"].clone())?;
        if !wire::is_hex(&ticket, 32) {
            return Err(malformed());
        }
        Ok(ticket)
    }

    pub fn operation(&self, ticket: &str) -> Result<Operation> {
        decode(self.manage(None, "operation", ticket, json!({}))?)
    }

    pub fn cancel(&self, ticket: &str) -> Result<Operation> {
        decode(self.manage(None, "cancel", ticket, json!({}))?)
    }

    pub fn launch(&self, path: &Path, build: &str, name: &str, ticket: &str) -> Result<Target> {
        self.launch_with_options(path, build, name, ticket, LaunchOptions::default())
    }

    pub fn launch_with_options(
        &self,
        path: &Path,
        build: &str,
        name: &str,
        ticket: &str,
        options: LaunchOptions,
    ) -> Result<Target> {
        let mut args = options.args(path, build)?;
        args["name"] = name.into();
        decode_target(self.manage(None, "launch", ticket, args)?)
    }

    /// Pass a declared custom URL to the first application scene. An
    /// accepted launch is not proof that the app routed the URL.
    pub fn launch_with_url(
        &self,
        path: &Path,
        build: &str,
        name: &str,
        ticket: &str,
        options: LaunchOptions,
        url: &str,
    ) -> Result<Target> {
        wire::custom_scheme(url)?;
        let mut args = options.args(path, build)?;
        args["name"] = name.into();
        args["initial_url"] = url.into();
        decode_target(self.manage(None, "launch", ticket, args)?)
    }

    pub fn relaunch(
        &self,
        target: &Target,
        path: &Path,
        build: &str,
        ticket: &str,
    ) -> Result<Target> {
        self.relaunch_with_options(target, path, build, ticket, LaunchOptions::default())
    }

    pub fn relaunch_with_options(
        &self,
        target: &Target,
        path: &Path,
        build: &str,
        ticket: &str,
        options: LaunchOptions,
    ) -> Result<Target> {
        self.resume_instance(target, ticket, options.args(path, build)?)
    }

    /// Set an initial URL for this generation only. A subsequent ordinary
    /// relaunch inherits the device settings but never replays the URL.
    pub fn relaunch_with_url(
        &self,
        target: &Target,
        path: &Path,
        build: &str,
        ticket: &str,
        options: LaunchOptions,
        url: &str,
    ) -> Result<Target> {
        wire::custom_scheme(url)?;
        let mut args = options.args(path, build)?;
        args["initial_url"] = url.into();
        self.resume_instance(target, ticket, args)
    }

    fn resume_instance(&self, target: &Target, ticket: &str, args: Value) -> Result<Target> {
        let next = decode_target(self.manage(Some(target), "relaunch", ticket, args)?)?;
        if target.instance != next.instance || target.generation == next.generation {
            return Err(malformed());
        }
        Ok(next)
    }

    pub fn clone_instance(
        &self,
        target: &Target,
        name: &str,
        options: CloneOptions,
        ticket: &str,
    ) -> Result<Target> {
        let mut args = json!(options);
        args["name"] = name.into();
        let next = decode_clone(self.manage(Some(target), "clone", ticket, args)?)?;
        if target.instance == next.instance || target.generation == next.generation {
            return Err(malformed());
        }
        Ok(next)
    }

    pub fn status(&self, target: &Target) -> Result<Status> {
        decode_status(target, self.manage(Some(target), "status", "", json!({}))?)
    }

    pub fn renew(&self, target: &Target, ticket: &str) -> Result<Submission<Lease>> {
        decode(self.manage(Some(target), "renew", ticket, json!({}))?)
    }

    pub fn stop(&self, target: &Target) -> Result<Value> {
        self.manage(Some(target), "stop", "", json!({}))
    }

    pub fn reconcile(&self, target: &Target) -> Result<Status> {
        decode_status(
            target,
            self.manage(Some(target), "reconcile", "", json!({}))?,
        )
    }

    pub fn grant(&self, target: &Target, role: &str) -> Result<Client> {
        let reply = self.manage(Some(target), "grant", "", json!({"role":role}))?;
        let auth: String = decode(reply["auth"].clone())?;
        if !wire::is_hex(&auth, 64) {
            return Err(malformed());
        }
        Ok(Self {
            auth,
            ..self.clone()
        })
    }

    pub fn dispose(&self, target: &Target, ticket: &str) -> Result<Submission<Status>> {
        decode(self.manage(Some(target), "dispose", ticket, json!({}))?)
    }

    pub fn connect(&self, target: &Target) -> Result<Control> {
        let pipe = Pipe::open(self, "control")?;
        let mut control = Control {
            client: self.clone(),
            pipe,
            target: target.clone(),
            hello: Value::Null,
        };
        let hello = control.call("hello", "", json!({}))?;
        validate_hello(target, &hello)?;
        control.hello = hello;
        Ok(control)
    }
}

fn validate_hello(target: &Target, hello: &Value) -> Result<()> {
    if hello["instance"] != target.instance
        || hello["generation"] != target.generation
        || hello["protocol"] != 2
        || hello["engine"] != "appsim"
        || hello["version"].as_str().is_none_or(str::is_empty)
        || !hello["build"].as_str().is_some_and(|s| wire::is_hex(s, 64))
        || !hello["fidelity"].is_object()
        || !hello["commands"]
            .as_array()
            .is_some_and(|c| !c.is_empty() && c.iter().all(Value::is_string))
    {
        return Err(malformed());
    }
    tools::validate_hello(hello)?;
    camera::negotiated(hello)?;
    microphone::validate_hello(hello)?;
    device::edit_keys(hello)?;
    adjustment::negotiated(hello)?;
    announcements::negotiated(hello)?;
    console::negotiated(hello)?;
    display::negotiated(hello, "display_setting")?;
    display::negotiated(hello, "accessibility_setting")?;
    Ok(())
}

fn decode_status(target: &Target, value: Value) -> Result<Status> {
    if ["capture_announcements", "synthetic_microphone"]
        .iter()
        .any(|key| value.get(*key).is_some_and(|flag| !flag.is_boolean()))
    {
        return Err(malformed());
    }
    ToolOptions::from_fields(&value).map_err(|_| malformed())?;
    let status: Status = decode(value)?;
    if status.target != *target
        || !wire::is_hex(&status.build, 64)
        || status
            .loopback_port
            .is_some_and(|port| port == 0 || status.offline != Some(true))
    {
        return Err(malformed());
    }
    Ok(status)
}

fn decode_target(value: Value) -> Result<Target> {
    let target: Target = decode(value)?;
    if wire::is_hex(&target.instance, 32) && wire::is_hex(&target.generation, 32) {
        Ok(target)
    } else {
        Err(malformed())
    }
}

// A launch returns an admission handle immediately. A clone promises a
// published copy, so an operation lookup that merely identifies a pending
// or discarded destination must not become a successful clone result.
fn decode_clone(value: Value) -> Result<Target> {
    if value.get("state").is_none() {
        return decode_target(value);
    }
    let operation: Operation = decode(value)?;
    match operation.state {
        OperationState::Complete => {
            let target = operation.target().ok_or_else(malformed)?;
            let result = operation.result.ok_or_else(malformed)?;
            if decode_target(result["value"].clone())? != target {
                return Err(malformed());
            }
            Ok(target)
        }
        OperationState::Canceled => Err(ClientError("canceled".into())),
        OperationState::Rejected => {
            let result = operation.result.ok_or_else(malformed)?;
            Err(wire::Error::from_peer(result["error"].as_str().ok_or_else(malformed)?).into())
        }
        _ => Err(ClientError("outcome_unknown".into())),
    }
}

pub struct Control {
    client: Client,
    pipe: Pipe,
    target: Target,
    pub hello: Value,
}

impl Control {
    pub fn call(&mut self, cmd: &str, ticket: &str, args: Value) -> Result<Value> {
        if let Some(tool) = tools::command(cmd) {
            return self.tool_call(tool, cmd, ticket, args);
        }
        // Video switches protocols after the JSON header. It requires its
        // own process and must never consume the next control response.
        if cmd == "stream" {
            return Err(ClientError("unsupported".into()));
        }
        if matches!(cmd, "console" | "announcements") {
            if !ticket.is_empty() {
                return Err(ClientError("invalid_request".into()));
            }
            // Keep the same projection even for callers of the raw JSON API.
            return if cmd == "announcements" {
                self.read_announcements(args).map(|page| json!(page))
            } else {
                self.read_console(args).map(|page| json!(page))
            };
        }
        if matches!(cmd, "notification_status" | "background_notification") {
            self.validate_notification(cmd, ticket, &args)?;
        }
        if cmd == "fill" {
            wire::fill(&args)?;
            if self.can_drive()? == Some(false) {
                return Err(ClientError("denied".into()));
            }
        }
        if cmd == "key" {
            let key = args["key"].as_str().unwrap_or_default();
            if key.is_empty()
                || args.as_object().is_none_or(|fields| fields.len() != 2)
                || args["revision"].as_u64().is_none()
            {
                return Err(ClientError("invalid_request".into()));
            }
            if !device::edit_keys(&self.hello)?.contains(key) {
                return Err(ClientError("unsupported".into()));
            }
            if self.can_drive()? == Some(false) {
                return Err(ClientError("denied".into()));
            }
        }
        if cmd == "adjust" {
            wire::adjust(&args)?;
            self.require_adjustment()?;
        }
        if cmd == "microphone_source" {
            if !microphone::validate_hello(&self.hello)?
                || self.hello["supports_microphone_wav"] != true
            {
                return Err(ClientError("unsupported".into()));
            }
            if self.can_drive()? != Some(true) {
                return Err(ClientError("denied".into()));
            }
        }
        if cmd == "camera_source" {
            if args["source"].is_string() && self.hello["supports_camera_png"] != true {
                return Err(ClientError("unsupported".into()));
            }
            if camera::negotiated(&self.hello)? != Some(true) {
                return Err(ClientError("unsupported".into()));
            }
            if self.can_drive()? == Some(false) {
                return Err(ClientError("denied".into()));
            }
        }
        if matches!(cmd, "display_setting" | "accessibility_setting") {
            if cmd == "display_setting" {
                wire::display_setting(&args)?;
            } else {
                wire::accessibility_setting(&args)?;
            }
            if !display::negotiated(&self.hello, cmd)? {
                return Err(ClientError("unsupported".into()));
            }
            if self.can_drive()? != Some(true) {
                return Err(ClientError("denied".into()));
            }
            if !wire::is_hex(ticket, 32) {
                return Err(ClientError("invalid_request".into()));
            }
        }
        if cmd != "hello"
            && !self.hello["commands"]
                .as_array()
                .is_some_and(|a| a.iter().any(|v| v == cmd))
        {
            return Err(ClientError("unknown_command".into()));
        }
        if cmd == "tree" {
            let containers = args["containers"] == true;
            let since = args["since"].as_str().map(str::to_owned);
            let mut reply = self.exchange_live(cmd, ticket, args)?;
            if reply["unchanged"] == true {
                if !observations::valid_unchanged(&reply, since.as_deref()) {
                    return Err(malformed());
                }
            } else if !wire::sanitize_tree(&mut reply, containers) {
                return Err(malformed());
            }
            return Ok(reply);
        }
        if cmd == "hit_test" {
            let query = wire::HitQuery::parse(&args)?;
            if query.containers {
                observations::require_containers(&self.hello)?;
            }
            let mut reply = self.exchange_live(cmd, ticket, args)?;
            if !wire::sanitize_tree(&mut reply, query.containers) {
                return Err(malformed());
            }
            Hit::validate(&mut reply, &query)?;
            return Ok(reply);
        }
        let reply = self.exchange_live(cmd, ticket, args)?;
        if cmd == "notification_status" {
            return Ok(json!(NotificationStatus::from_reply(reply)?));
        }
        if cmd == "look" {
            DisplaySettings::validate_look(
                &reply,
                display::negotiated(&self.hello, "display_setting")?,
            )?;
            AccessibilitySettings::validate_look(
                &reply,
                display::negotiated(&self.hello, "accessibility_setting")?,
            )?;
        }
        Ok(reply)
    }

    fn exchange_live(&mut self, cmd: &str, ticket: &str, args: Value) -> Result<Value> {
        let mut request = self.client.request(Some(&self.target), cmd, ticket, args);
        request.v = 2;
        self.pipe.exchange(&request)
    }

    pub fn tree(&mut self) -> Result<Tree> {
        Tree::parse(self.call("tree", "", json!({}))?)
    }

    pub fn tap(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        x: f64,
        y: f64,
    ) -> Result<Submission<Dispatch>> {
        geometry.check_point(x, y)?;
        self.dispatch(
            "touch",
            ticket,
            json!({"x":x,"y":y,"revision":geometry.revision}),
        )
    }

    pub fn screenshot(&mut self) -> Result<Vec<u8>> {
        Ok(self.capture()?.png)
    }

    pub fn capture(&mut self) -> Result<Capture> {
        Capture::decode(self.call("shot", "", json!({}))?, None)
    }

    /// Request one, two or three pixels per logical point. Require an explicit
    /// scale from the peer and matching dimensions in the PNG header.
    pub fn capture_at_scale(&mut self, scale: u8) -> Result<Capture> {
        if !(1..=3).contains(&scale) {
            return Err(ClientError("invalid_request".into()));
        }
        Capture::decode(self.call("shot", "", json!({"scale":scale}))?, Some(scale))
    }
}

struct Pipe {
    process: Child,
    input: Timed<ChildStdin>,
    output: BufReader<Timed<ChildStdout>>,
    closed: bool,
}

impl Pipe {
    fn open(client: &Client, mode: &str) -> Result<Self> {
        let mut engine = Command::new(&client.executable);
        if let Some(root) = &client.root {
            engine.env("APPSIM_RUST_ROOT", root);
        }
        let mut process = engine
            .arg(mode)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|_| ClientError("engine_unavailable".into()))?;
        let input = Timed::private(process.stdin.take().unwrap());
        let output = Timed::private(process.stdout.take().unwrap());
        let (Ok(input), Ok(output)) = (input, output) else {
            let _ = process.kill();
            let _ = process.wait();
            return Err(ClientError("engine_unavailable".into()));
        };
        Ok(Self {
            process,
            input,
            output: BufReader::new(output),
            closed: false,
        })
    }

    fn exchange(&mut self, request: &Request) -> Result<Value> {
        request.validate(request.v == 2)?;
        if self.closed {
            return Err(ClientError("disconnected".into()));
        }
        if serde_json::to_vec(request).map_err(|_| malformed())?.len() >= wire::REQUEST_LIMIT {
            return Err(ClientError("oversize".into()));
        }
        let timeout = match request.cmd.as_str() {
            "inspect" | "launch" | "clone" | "relaunch" | "dispose" => 120_000,
            "reconcile" => 10_000,
            _ => request.timeout_ms + 1_000,
        };
        let deadline = Instant::now() + Duration::from_millis(timeout);
        self.input.until(Some(deadline));
        self.output.get_mut().until(Some(deadline));
        self.closed = true;
        let reply = wire::write(&mut self.input, request)
            .map_err(ClientError::from)
            .and_then(|()| read_reply(&mut self.output, request))
            .map_err(|e| {
                // A corrupted live stream is unusable. Release any held
                // contact immediately, even if the caller retains Control.
                if request.v == 2 {
                    self.terminate();
                }
                lost_reply(request, e)
            })?;
        self.closed = false;
        reply
    }

    fn terminate(&mut self) {
        // Only our own short-lived CLI bridge is a child of this SDK process.
        if matches!(self.process.try_wait(), Ok(None)) {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }

    fn finish(&mut self) -> Result<()> {
        let end = Instant::now() + Duration::from_secs(1);
        loop {
            if let Some(status) = self
                .process
                .try_wait()
                .map_err(|_| ClientError("disconnected".into()))?
            {
                return if status.success() {
                    Ok(())
                } else {
                    Err(malformed())
                };
            }
            if Instant::now() >= end {
                return Err(ClientError("deadline".into()));
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

fn lost_reply(request: &Request, error: ClientError) -> ClientError {
    if !request.ticket.is_empty() && !matches!(request.cmd.as_str(), "operation" | "cancel") {
        ClientError("outcome_unknown".into())
    } else {
        error
    }
}

// The outer result describes the integrity of the channel. Only a fully
// correlated peer response (including a rejection) allows the next call.
fn read_reply(output: &mut impl BufRead, request: &Request) -> Result<Result<Value>> {
    let mut chunks = String::new();
    let mut index = 0;
    loop {
        let response: Value = wire::read(output, wire::JSON_LIMIT + 1024)?;
        if response["id"] != request.id || response["v"] != request.v {
            return Err(malformed());
        }
        if !request.ticket.is_empty() && response["ticket"] != request.ticket
            || !request.instance.is_empty()
                && (response["instance"] != request.instance
                    || response["generation"] != request.generation)
        {
            return Err(malformed());
        }
        if ["error", "ok", "chunk"]
            .iter()
            .filter(|key| response.get(**key).is_some())
            .count()
            != 1
        {
            return Err(malformed());
        }
        if let Some(code) = response["error"].as_str() {
            // A control failure can follow a sensitive request. Never put
            // arbitrary peer text in the displayable client error.
            if request.v == 2 {
                return Ok(Err(wire::Error::from_peer(code).into()));
            }
            return Ok(Err(ClientError(code.into())));
        }
        if let Some(chunk) = response["chunk"].as_str() {
            if request.cmd != "shot"
                || response["index"] != index
                || chunk.is_empty()
                || chunk.len() > wire::IMAGE_CHUNK
                || chunks.len() + chunk.len() > wire::IMAGE_LIMIT.div_ceil(3) * 4
            {
                return Err(malformed());
            }
            chunks.push_str(chunk);
            index += 1;
            continue;
        }
        let mut value = response.get("ok").cloned().ok_or_else(malformed)?;
        if request.cmd == "shot" {
            value
                .as_object_mut()
                .ok_or_else(malformed)?
                .insert("data".into(), Value::String(chunks));
        }
        return Ok(Ok(value));
    }
}

impl Drop for Pipe {
    fn drop(&mut self) {
        self.terminate();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn receive(input: &mut impl BufRead, request: &Request) -> Result<Value> {
        read_reply(input, request)?
    }

    #[test]
    fn confirmed_queue_timeout_is_distinct_from_lost_input_receipt() {
        let mut req = sample();
        req.cmd = "touch".into();
        req.ticket = "1".repeat(32);
        let frame = format!("{}\n", wire::envelope(&req, json!({"error":"deadline"})));
        let result = read_reply(&mut frame.as_bytes(), &req).map_err(|e| lost_reply(&req, e));
        assert_eq!(result, Ok(Err(ClientError("deadline".into()))));
        let lost = read_reply(&mut &b""[..], &req).map_err(|e| lost_reply(&req, e));
        assert_eq!(lost, Err(ClientError("outcome_unknown".into())));
    }

    #[test]
    fn control_errors_expose_only_known_codes() {
        let mut req = sample();
        req.v = 2;
        req.ticket = "1".repeat(32);
        for cmd in ["type", "fill"] {
            req.cmd = cmd.into();
            for (error, expected) in [("no_focus", "no_focus"), ("private input", "engine_failed")]
            {
                let frame = format!("{}\n", wire::envelope(&req, json!({"error":error})));
                assert_eq!(
                    receive(&mut frame.as_bytes(), &req).unwrap_err().0,
                    expected
                );
            }
            assert_eq!(
                lost_reply(&req, ClientError("disconnected".into())).0,
                "outcome_unknown"
            );
        }
    }

    #[test]
    fn unpublished_clones_are_never_successful_replies() {
        let target = Target {
            instance: "1".repeat(32),
            generation: "2".repeat(32),
        };
        let mut prior = json!({"state":"complete","instance":target.instance,
            "generation":target.generation,"result":{"value":target}});
        assert_eq!(decode_clone(prior.clone()).unwrap(), target);
        for state in ["dispatching", "unknown", "future", "queued"] {
            prior["state"] = state.into();
            assert_eq!(
                decode_clone(prior.clone()).unwrap_err().0,
                "outcome_unknown"
            );
        }
        prior["state"] = "complete".into();
        prior["result"]["value"]["instance"] = "4".repeat(32).into();
        assert_eq!(decode_clone(prior.clone()), Err(malformed()));
        prior["state"] = "rejected".into();
        prior["result"] = json!({"error":"unsafe_storage"});
        assert_eq!(decode_clone(prior).unwrap_err().0, "unsafe_storage");
    }
    fn sample() -> Request {
        Client::new("unused", credential()).request(None, "reserve", "", json!({}))
    }

    #[test]
    fn controlled_peer_cannot_change_request_binding() {
        let mut req = sample();
        req.instance = "2".repeat(32);
        req.generation = "3".repeat(32);
        req.ticket = "4".repeat(32);
        let good = wire::envelope(&req, json!({"ok":{"extra":true},"optional":12}));
        let read = |value: &Value| receive(&mut format!("{value}\n").as_bytes(), &req);
        assert_eq!(read(&good), Ok(json!({"extra":true})));
        for field in ["v", "id", "ticket", "instance", "generation"] {
            let mut bad = good.clone();
            bad[field] = Value::Null;
            assert_eq!(read(&bad), Err(malformed()));
        }
        let mut bad = good.clone();
        bad["error"] = "fake".into();
        assert_eq!(read(&bad), Err(malformed()));
        let operation: Operation = decode(json!({"state":"future_state","extra":true})).unwrap();
        assert_eq!(operation.state, OperationState::Unknown);
    }

    #[test]
    fn edit_keys_require_a_consistent_capability_list() {
        let target = Target {
            instance: "1".repeat(32),
            generation: "2".repeat(32),
        };
        let mut hello = json!({"instance":target.instance,"generation":target.generation,
            "engine":"appsim","version":"0.1.0","protocol":2,"build":"3".repeat(64),
            "commands":["hello","key"],"fidelity":{"key":"focused_field"}});
        validate_hello(&target, &hello).unwrap();
        hello["edit_keys"] = json!([
            "return",
            "select_all",
            "delete_backward",
            "copy",
            "future_v2"
        ]);
        for can_drive in [true, false] {
            hello["can_drive"] = can_drive.into();
            validate_hello(&target, &hello).unwrap();
        }
        for (field, value) in [
            ("commands", json!(["hello"])),
            ("commands", json!(["hello", "key", "key"])),
            ("can_drive", json!("true")),
            ("fidelity", json!({})),
            ("fidelity", json!({"key":"native"})),
            ("edit_keys", Value::Null),
            ("edit_keys", json!("copy")),
            ("edit_keys", json!({"copy":true})),
            ("edit_keys", json!([])),
            ("edit_keys", json!(["return", "select_all", "copy"])),
        ] {
            let mut bad = hello.clone();
            bad[field] = value;
            assert_eq!(validate_hello(&target, &bad), Err(malformed()));
        }
        for name in [
            Value::Null,
            json!(true),
            json!(3),
            json!({"cut":null}),
            json!(""),
            json!("Copy"),
            json!("move left"),
            json!("after\0"),
            json!("a__b"),
            json!("a".repeat(33)),
            json!("copy"),
            json!("future_v2"),
        ] {
            let mut bad = hello.clone();
            bad["edit_keys"].as_array_mut().unwrap().push(name);
            assert_eq!(validate_hello(&target, &bad), Err(malformed()));
        }
    }

    #[test]
    fn reject_incomplete_or_mismatched_live_negotiation() {
        let target = Target {
            instance: "1".repeat(32),
            generation: "2".repeat(32),
        };
        let good = json!({"instance":target.instance,"generation":target.generation,
            "engine":"appsim","version":"0.1.0","protocol":2,"build":"3".repeat(64),
            "commands":["hello","tree","future"],"fidelity":{"tree":"partial"},"future_field":2});
        validate_hello(&target, &good).unwrap();
        for field in [
            "instance",
            "generation",
            "engine",
            "version",
            "protocol",
            "build",
            "commands",
            "fidelity",
        ] {
            let mut altered = good.clone();
            altered.as_object_mut().unwrap().remove(field);
            assert_eq!(validate_hello(&target, &altered), Err(malformed()));
        }
        let status = json!({"instance":target.instance,"generation":target.generation,
            "stage":"running","health":"interactive","cleanup":"pending","storage":"allocated",
            "build":"3".repeat(64),"history":false,"expires_ms":1000,"future_field":true});
        let legacy = decode_status(&target, status.clone()).unwrap();
        assert!(legacy.confirmed_ms.is_none());
        assert!(legacy.synthetic_camera.is_none());
        assert!(legacy.synthetic_microphone.is_none());
        assert!(legacy.capture_announcements.is_none());
        assert_eq!(
            (legacy.profile, legacy.offline, legacy.loopback_port),
            (None, None, None)
        );
        let mut extended = status.clone();
        extended["profile"] = "iphone-15-pro".into();
        extended["offline"] = false.into();
        for bad in [Value::Null, json!(1), json!("true")] {
            extended["capture_announcements"] = bad;
            assert!(decode_status(&target, extended.clone()).is_err());
        }
        extended["capture_announcements"] = true.into();
        let current = decode_status(&target, extended.clone()).unwrap();
        assert_eq!(current.profile.as_deref(), Some("iphone-15-pro"));
        assert_eq!(current.offline, Some(false));
        assert_eq!(current.capture_announcements, Some(true));
        extended["synthetic_camera"] = true.into();
        assert!(decode_status(&target, extended.clone()).is_ok());
        extended["synthetic_camera"] = false.into();
        for bad in [Value::Null, json!(1), json!("true")] {
            extended["synthetic_microphone"] = bad;
            assert!(decode_status(&target, extended.clone()).is_err());
        }
        extended["synthetic_microphone"] = false.into();
        extended["loopback_port"] = 8080.into();
        assert!(decode_status(&target, extended.clone()).is_err());
        extended["offline"] = true.into();
        extended["synthetic_microphone"] = true.into();
        assert_eq!(
            decode_status(&target, extended).unwrap().loopback_port,
            Some(8080)
        );
        let other = Target {
            instance: "4".repeat(32),
            ..target
        };
        assert!(decode_status(&other, status).is_err());
    }

    #[test]
    fn captures_require_valid_geometry_and_a_matching_digest() {
        let mut png = Vec::new();
        {
            let encoder = png::Encoder::new(&mut png, 6, 9);
            encoder
                .write_header()
                .unwrap()
                .write_image_data(&[0; 54])
                .unwrap();
        }
        let valid = json!({"geometry":{"width":6,"height":9,"revision":42},
            "data":STANDARD.encode(&png),"length":png.len(),"future":true,
            "sha256":format!("{:x}",Sha256::digest(&png))});
        let image = Capture::decode(valid.clone(), None).unwrap();
        assert_eq!(image.geometry.revision, 42);
        assert_eq!(image.scale, 1);
        assert_eq!(image.png, png);
        assert!(Capture::decode(valid.clone(), Some(1)).is_err());
        for field in ["geometry", "length", "sha256", "data"] {
            let mut wrong = valid.clone();
            wrong[field] = Value::Null;
            assert!(Capture::decode(wrong, None).is_err());
        }
        let mut scaled = valid;
        scaled["scale"] = 3.into();
        scaled["geometry"]["width"] = 2.into();
        scaled["geometry"]["height"] = 3.into();
        assert_eq!(Capture::decode(scaled.clone(), Some(3)).unwrap().scale, 3);
        assert!(Capture::decode(scaled.clone(), Some(2)).is_err());
        for bad in [json!(null), json!(3.0), json!(true), json!("3"), json!(4)] {
            let mut wrong = scaled.clone();
            wrong["scale"] = bad;
            assert!(Capture::decode(wrong, Some(3)).is_err());
        }
        for height in [0, 2, 4] {
            scaled["geometry"]["height"] = height.into();
            assert!(Capture::decode(scaled.clone(), Some(3)).is_err());
        }
    }

    #[test]
    fn incomplete_and_reordered_images_are_rejected() {
        let mut req = sample();
        req.cmd = "shot".into();
        let frame = |i| {
            format!(
                "{}\n",
                wire::envelope(&req, json!({"chunk":"QUJD","index":i}))
            )
        };
        assert_eq!(
            receive(&mut frame(0).as_bytes(), &req),
            Err(ClientError("disconnected".into()))
        );
        assert_eq!(receive(&mut frame(1).as_bytes(), &req), Err(malformed()));
        let repeated = format!("{}{}", frame(0), frame(0));
        assert_eq!(receive(&mut repeated.as_bytes(), &req), Err(malformed()));
        let oversize = format!(
            "{}\n",
            wire::envelope(
                &req,
                json!({"chunk":"A".repeat(wire::IMAGE_CHUNK+1),"index":0})
            )
        );
        assert_eq!(receive(&mut oversize.as_bytes(), &req), Err(malformed()));
    }

    #[test]
    fn dropping_a_submitted_request_reaps_only_its_bridge_and_never_resends() {
        use std::io::BufRead;
        // An echoing peer preserves the exact bytes submitted by the SDK.
        // Stop after the write, with a reply pending, before consuming it.
        let dir = tempfile::tempdir().unwrap();
        let submitted = dir.path().join("submitted");
        let peer = Client::new("/usr/bin/tee", "1".repeat(64));
        let mut sibling = Pipe::open(&peer, "/dev/null").unwrap();
        let mut bridge = Pipe::open(&peer, submitted.to_str().unwrap()).unwrap();
        let mut request = peer.request(None, "launch", &"2".repeat(32), json!({"name":"fixture"}));
        request.id = "one".into();
        let until = Some(Instant::now() + Duration::from_secs(3));
        bridge.input.until(until);
        bridge.output.get_mut().until(until);
        wire::write(&mut bridge.input, &request).unwrap();
        assert!(!bridge.output.fill_buf().unwrap().is_empty());
        let pid = bridge.process.id();
        drop(bridge);
        assert_eq!(
            unsafe { libc::waitpid(pid as i32, std::ptr::null_mut(), libc::WNOHANG) },
            -1
        );
        assert_eq!(
            std::io::Error::last_os_error().raw_os_error(),
            Some(libc::ECHILD)
        );
        assert_eq!(
            std::fs::read_to_string(submitted).unwrap(),
            format!("{}\n", serde_json::to_string(&request).unwrap())
        );
        sibling.input.until(until);
        sibling.output.get_mut().until(until);
        wire::write(&mut sibling.input, &json!({"id":"other"})).unwrap();
        let reply: Value = wire::read(&mut sibling.output, 1024).unwrap();
        assert_eq!(reply["id"], "other");
    }

    #[test]
    fn dropping_an_idle_bridge_only_reaps_that_child() {
        let client = Client::new("/usr/bin/true", credential());
        let pipe = Pipe::open(&client, "control").unwrap();
        let pid = pipe.process.id();
        drop(pipe);
        let status = unsafe { libc::waitpid(pid as i32, std::ptr::null_mut(), libc::WNOHANG) };
        assert_eq!(status, -1);
        assert_eq!(
            std::io::Error::last_os_error().raw_os_error(),
            Some(libc::ECHILD)
        );
    }
}
