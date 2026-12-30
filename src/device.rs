use crate::{ClientError, Control, Dispatch, Geometry, Result, Submission, decode, malformed};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
    str::FromStr,
};

fn invalid() -> ClientError {
    ClientError("invalid_request".into())
}

/// One action on the focused editor. Clipboard actions use the instance clipboard.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EditKey {
    SelectAll,
    Return,
    DeleteBackward,
    Copy,
    Cut,
    Paste,
    MoveLeft,
    MoveRight,
    SelectLeft,
    SelectRight,
}

impl EditKey {
    /// The actions understood by this SDK. A peer can offer a smaller set.
    pub const ALL: &'static [Self] = &[
        Self::SelectAll,
        Self::Return,
        Self::DeleteBackward,
        Self::Copy,
        Self::Cut,
        Self::Paste,
        Self::MoveLeft,
        Self::MoveRight,
        Self::SelectLeft,
        Self::SelectRight,
    ];
}

const LEGACY_KEYS: [&str; 3] = ["select_all", "return", "delete_backward"];

/// A missing list preserves the original three actions. Extensions can be
/// advertised independently, including actions a newer peer understands.
pub(super) fn edit_keys(hello: &Value) -> Result<BTreeSet<&str>> {
    let Some(list) = hello.get("edit_keys") else {
        return Ok(LEGACY_KEYS.into());
    };
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    if commands.iter().filter(|cmd| *cmd == "key").count() != 1
        || hello["fidelity"]["key"] != "focused_field"
        || hello
            .get("can_drive")
            .is_some_and(|grant| !grant.is_boolean())
    {
        return Err(malformed());
    }
    let mut keys = BTreeSet::new();
    for value in list.as_array().ok_or_else(malformed)? {
        let name = value.as_str().ok_or_else(malformed)?;
        if name.len() > 32
            || !name.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
            || !name.split('_').all(|part| {
                !part.is_empty()
                    && part
                        .bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
            })
            || !keys.insert(name)
        {
            return Err(malformed());
        }
    }
    if !LEGACY_KEYS.iter().all(|key| keys.contains(key)) {
        return Err(malformed());
    }
    Ok(keys)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Orientation {
    Portrait,
    Landscape,
}

impl Orientation {
    fn supported(self, hello: &Value) -> Result<Option<bool>> {
        let Some(raw) = hello.get("orientations") else {
            return Ok(None);
        };
        let values = raw.as_array().ok_or_else(malformed)?;
        if values.is_empty() || !values.iter().all(Value::is_string) {
            return Err(malformed());
        }
        Ok(Some(values.contains(&json!(self))))
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum PhoneProfile {
    #[default]
    #[serde(rename = "iphone-17-pro")]
    Phone17Pro,
    #[serde(rename = "iphone-15-pro")]
    Phone15Pro,
    /// Synthetic compact layout with square display corners and a 2× scale.
    #[serde(rename = "iphone-compact")]
    PhoneCompact,
    /// Synthetic large phone with regular width in landscape.
    #[serde(rename = "iphone-large")]
    PhoneLarge,
    /// Synthetic full-screen tablet with regular width and height.
    #[serde(rename = "ipad-11")]
    Pad11,
}

impl PhoneProfile {
    /// Whether this layout selects the tablet idiom and bundle declarations.
    pub const fn is_tablet(self) -> bool {
        match self {
            Self::Phone17Pro | Self::Phone15Pro | Self::PhoneCompact | Self::PhoneLarge => false,
            Self::Pad11 => true,
        }
    }
}

impl FromStr for PhoneProfile {
    type Err = ClientError;

    fn from_str(value: &str) -> Result<Self> {
        serde_json::from_value(value.into()).map_err(|_| invalid())
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
pub enum Language {
    #[default]
    #[serde(rename = "en-US")]
    English,
    #[serde(rename = "pt-BR")]
    BrazilianPortuguese,
}

impl Language {
    pub fn tag(self) -> &'static str {
        match self {
            Self::English => "en-US",
            Self::BrazilianPortuguese => "pt-BR",
        }
    }
}

impl FromStr for Language {
    type Err = ClientError;

    fn from_str(value: &str) -> Result<Self> {
        serde_json::from_value(value.into()).map_err(|_| invalid())
    }
}

/// Omitted device settings are inherited on relaunch. A fresh launch defaults
/// to iPhone 17 Pro with offline mode and both synthetic inputs disabled.
/// Console and announcement capture require fresh opt-ins for every generation.
#[derive(Debug, Clone, Copy, Default, Serialize)]
pub struct LaunchOptions {
    /// Additional tools, selected separately on each launch.
    #[serde(flatten)]
    pub tools: crate::ToolOptions,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<Language>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<PhoneProfile>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offline: Option<bool>,
    /// One local TCP endpoint. Requires an explicit offline launch.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub loopback_port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub synthetic_camera: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub synthetic_microphone: Option<bool>,
    /// Minimum level for the in-memory, redacted console. Never inherited.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub console_level: Option<crate::ConsoleLevel>,
    /// Capture accessibility announcements in memory for this generation only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_announcements: Option<bool>,
    /// App drawing limit, independent of stream fps. Inherited on relaunch.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_rate: Option<u8>,
}

impl LaunchOptions {
    pub(super) fn args(self, path: &Path, build: &str) -> Result<Value> {
        self.tools
            .validate(self.offline == Some(true), self.loopback_port)?;
        if self.app_rate.is_some_and(|fps| !matches!(fps, 0 | 30..=60))
            || self.loopback_port == Some(0)
            || self.loopback_port.is_some() && self.offline != Some(true)
        {
            return Err(invalid());
        }
        let mut args = json!(self);
        args["path"] = path.to_str().ok_or_else(invalid)?.into();
        args["build"] = build.into();
        Ok(args)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Appearance {
    System,
    Light,
    Dark,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub enum TextSize {
    #[serde(rename = "XS")]
    ExtraSmall,
    #[serde(rename = "S")]
    Small,
    #[serde(rename = "M")]
    Medium,
    #[serde(rename = "L")]
    Large,
    #[serde(rename = "XL")]
    ExtraLarge,
    #[serde(rename = "XXL")]
    ExtraExtraLarge,
    #[serde(rename = "XXXL")]
    ExtraExtraExtraLarge,
    #[serde(rename = "AccessibilityM")]
    AccessibilityMedium,
    #[serde(rename = "AccessibilityL")]
    AccessibilityLarge,
    #[serde(rename = "AccessibilityXL")]
    AccessibilityExtraLarge,
    #[serde(rename = "AccessibilityXXL")]
    AccessibilityExtraExtraLarge,
    #[serde(rename = "AccessibilityXXXL")]
    AccessibilityExtraExtraExtraLarge,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Permission {
    #[serde(rename = "*")]
    All,
    Camera,
    Microphone,
    Photos,
    PhotosAdd,
    Contacts,
    Calendar,
    Reminders,
    Location,
    Motion,
    Notifications,
    Tracking,
    Speech,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PermissionState {
    Undetermined,
    Granted,
    Denied,
    Limited,
    Always,
    Once,
    GrantedApproximate,
    Provisional,
}

impl Permission {
    fn accepts(self, value: PermissionState) -> bool {
        use PermissionState::*;
        match value {
            Granted | Denied | Undetermined => true,
            Limited => matches!(self, Self::Photos | Self::Contacts | Self::Calendar),
            Always | Once | GrantedApproximate => self == Self::Location,
            Provisional => self == Self::Notifications,
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct SafeArea {
    pub top: f64,
    pub left: f64,
    pub bottom: f64,
    pub right: f64,
}

/// Foreground requested by the app for a visible phone status bar.
/// Decorations are a viewer choice and do not appear in app pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StatusBarStyle {
    Automatic,
    Light,
    Dark,
    #[serde(other)]
    Unknown,
}

/// Traits and insets measured on the same window as the geometry.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VisualTraits {
    pub idiom: String,
    pub horizontal: String,
    pub vertical: String,
    pub safe_area: SafeArea,
    pub body_point_size: f64,
    pub titlebar: String,
    pub status_bar_height: f64,
    /// Older engines may only report the host height.
    pub status_bar_visible: Option<bool>,
    /// Absent when hidden, unresolved or running an older engine.
    pub status_bar_style: Option<StatusBarStyle>,
    /// Optional app-local time from a standalone geometry query. Viewer decoration only.
    pub status_bar_time: Option<String>,
}

/// Display scale and orientation accompany the logical point coordinate
/// space. Older engines may omit visual diagnostics.
#[derive(Debug, Deserialize)]
pub struct Surface {
    #[serde(flatten)]
    pub geometry: Geometry,
    pub scale: f64,
    pub orientation: i64,
    pub visual: Option<VisualTraits>,
}

impl Surface {
    fn from_reply(mut value: Value) -> Result<Self> {
        let surface: Self = decode(value.get_mut("geometry").ok_or_else(malformed)?.take())?;
        if !surface.geometry.valid()
            || surface.scale <= 0.0
            || surface.visual.as_ref().is_some_and(|visual| {
                visual.status_bar_time.as_deref().is_some_and(|time| {
                    visual.status_bar_visible != Some(true) || !crate::wire::valid_status_time(time)
                })
            })
        {
            return Err(malformed());
        }
        Ok(surface)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AppState {
    Foreground,
    Background,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HostState {
    Active,
    Inactive,
    Background,
    /// Only a scene can be unattached.
    Unattached,
    #[serde(other)]
    Unknown,
}

/// The simulated app state and the independently observed host states.
/// A simulated background transition leaves the host process running.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Lifecycle {
    pub geometry: Geometry,
    pub state: AppState,
    pub simulated: bool,
    pub host_application_state: HostState,
    pub host_scene_state: HostState,
    pub process_suspended: bool,
}

impl Lifecycle {
    fn from_reply(value: Value) -> Result<Self> {
        let observed: Self = decode(value)?;
        if !observed.geometry.valid()
            || !observed.simulated
            || observed.process_suspended
            || observed.host_application_state == HostState::Unattached
        {
            return Err(malformed());
        }
        Ok(observed)
    }
}

/// Aggregate counts for the observed subset of this generation's requests.
/// No request identifiers or contents are retained. A zero count alone
/// cannot establish that the app made no requests.
#[derive(Debug, Deserialize)]
pub struct Traffic {
    pub geometry: Geometry,
    pub partial: bool,
    pub available: bool,
    pub started: u64,
    pub in_flight: u64,
    /// Includes transport failures and cancellations.
    pub completed: u64,
    /// Transport failures and cancellations, independent of HTTP status.
    pub failed: u64,
    pub http_responses: u64,
    pub http_errors: u64,
    pub bytes_received: u64,
    pub bytes_sent: u64,
    pub duration_ms: u64,
}

impl Traffic {
    fn from_reply(value: Value) -> Result<Self> {
        let counts: Self = decode(value)?;
        if !counts.geometry.valid()
            || !counts.partial
            || counts.completed.checked_add(counts.in_flight) != Some(counts.started)
            || counts.failed > counts.completed
            || counts.http_responses > counts.completed
            || counts.http_errors > counts.http_responses
        {
            return Err(malformed());
        }
        Ok(counts)
    }
}

/// The app's observed traits. The scale here is the display scale, which can
/// differ from the requested PNG scale. Text is the platform category string.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Look {
    pub geometry: Geometry,
    pub size: [f64; 2],
    /// Top, left, bottom and right in logical points.
    pub safe_area: [f64; 4],
    pub status_bar: f64,
    pub style: Appearance,
    pub size_class: String,
    pub scale: f64,
    pub text: String,
    pub orientation: i64,
    pub idiom: i64,
    pub model: String,
    pub machine: String,
    pub system: String,
    pub locale: String,
    pub zone: String,
    pub keyboard_up: bool,
    pub keyboard_shown: u64,
    pub keyboard_frame: String,
    pub reduce_motion: bool,
    /// Omitted by legacy engines. All values describe the same observation.
    #[serde(rename = "display_settings")]
    pub display_settings: Option<crate::DisplaySettings>,
    /// App-visible accessibility status. Independent of display preferences.
    #[serde(rename = "accessibility_settings")]
    pub accessibility_settings: Option<crate::AccessibilitySettings>,
}

#[derive(Debug, Deserialize)]
pub struct Permissions {
    pub geometry: Geometry,
    pub states: BTreeMap<String, PermissionState>,
    pub waiting: Vec<String>,
    pub next: PermissionState,
    /// Process-local service state. A legacy engine may omit this field.
    /// The saved app permission remains in `states["location"]`.
    #[serde(rename = "locationServicesEnabled")]
    pub location_services_enabled: Option<bool>,
}

fn supports_location_services(hello: &Value) -> Result<bool> {
    match hello.get("supports_location_services") {
        None => Ok(false),
        Some(Value::Bool(enabled)) => Ok(*enabled),
        _ => Err(malformed()),
    }
}

impl Permissions {
    fn from_reply(reply: Value, required: bool) -> Result<Self> {
        match reply.get("locationServicesEnabled") {
            Some(Value::Bool(_)) => {}
            None if !required => {}
            _ => return Err(malformed()),
        }
        let current: Self = decode(reply)?;
        if !current.geometry.valid() || !Permission::All.accepts(current.next) {
            return Err(malformed());
        }
        Ok(current)
    }
}

/// Instance-local text. Debug formatting deliberately excludes the contents.
#[derive(Deserialize)]
pub struct Clipboard {
    pub geometry: Geometry,
    pub text: String,
}

impl std::fmt::Debug for Clipboard {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Clipboard")
            .field("geometry", &self.geometry)
            .finish_non_exhaustive()
    }
}

fn valid_text(text: &str, max_bytes: usize) -> bool {
    text.len() <= max_bytes && !text.contains('\0')
}

fn validate_link(url: &str) -> Result<()> {
    crate::wire::custom_scheme(url)?;
    Ok(())
}

/// A contact's endpoints in the logical points of a single geometry revision.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub struct Contact {
    pub x: f64,
    pub y: f64,
    pub to_x: f64,
    pub to_y: f64,
}

/// One phase of a single continuous contact. The tap count on begin is
/// UIKit metadata (1 or 2), not a request to generate a second contact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "phase", rename_all = "lowercase")]
pub enum PointerPhase {
    Begin { tap_count: u8 },
    Move,
    End,
    Cancel,
}

/// Make a fresh public contact identifier. Its lifetime is limited to the
/// control stream that submitted the corresponding begin event.
pub fn pointer_id() -> String {
    crate::credential()[..32].to_owned()
}

impl Control {
    /// Keep one control stream and pointer ID for the whole gesture. Reserve
    /// a distinct ticket per phase. A stationary move keeps the contact alive
    /// for up to five more seconds, with a total contact limit of one minute.
    pub fn pointer(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        pointer_id: &str,
        phase: PointerPhase,
        x: f64,
        y: f64,
    ) -> Result<Submission<Dispatch>> {
        if !crate::wire::is_hex(pointer_id, 32)
            || matches!(phase, PointerPhase::Begin { tap_count } if !matches!(tap_count, 1 | 2))
        {
            return Err(invalid());
        }
        geometry.check_point(x, y)?;
        let mut args = json!(phase);
        args["pointer_id"] = pointer_id.into();
        args["revision"] = geometry.revision.into();
        args["x"] = x.into();
        args["y"] = y.into();
        self.dispatch("pointer", ticket, args)
    }

    /// Both taps share one dispatch receipt. Do not repeat either tap if the response is lost.
    pub fn double_tap(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        x: f64,
        y: f64,
    ) -> Result<Submission<Dispatch>> {
        geometry.check_point(x, y)?;
        self.dispatch(
            "double_tap",
            ticket,
            json!({"x":x,"y":y,"revision":geometry.revision}),
        )
    }

    /// Move two to five contacts simultaneously along straight paths.
    pub fn multi_touch(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        contacts: &[Contact],
        ms: u64,
    ) -> Result<Submission<Dispatch>> {
        if !(2..=5).contains(&contacts.len()) || !(50..=4000).contains(&ms) {
            return Err(invalid());
        }
        for contact in contacts {
            geometry.check_point(contact.x, contact.y)?;
            geometry.check_point(contact.to_x, contact.to_y)?;
        }
        self.dispatch(
            "multi_touch",
            ticket,
            json!({"points":contacts,"ms":ms,"revision":geometry.revision}),
        )
    }
    pub fn surface(&mut self) -> Result<Surface> {
        Surface::from_reply(self.call("geometry", "", json!({}))?)
    }

    pub fn lifecycle(&mut self) -> Result<Lifecycle> {
        Lifecycle::from_reply(self.call("lifecycle", "", json!({}))?)
    }

    /// Submit a simulated transition. Use lifecycle() to observe the result.
    pub fn app_state(&mut self, ticket: &str, value: AppState) -> Result<Submission<Dispatch>> {
        self.dispatch("app_state", ticket, json!({"value":value}))
    }

    pub fn traffic(&mut self) -> Result<Traffic> {
        Traffic::from_reply(self.call("traffic", "", json!({}))?)
    }

    pub(super) fn dispatch(
        &mut self,
        cmd: &str,
        ticket: &str,
        args: Value,
    ) -> Result<Submission<Dispatch>> {
        let reply: Submission<Dispatch> = decode(self.call(cmd, ticket, args)?)?;
        if let Submission::New(receipt) = &reply
            && (!receipt.dispatched || receipt.sequence == 0)
        {
            return Err(malformed());
        }
        Ok(reply)
    }

    /// Send UTF-8 text to the currently focused field. U+0008 deletes
    /// backward. A single submission may contain at most 512 bytes.
    pub fn type_text(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        text: &str,
    ) -> Result<Submission<Dispatch>> {
        if !geometry.valid() || text.is_empty() || !valid_text(text, 512) {
            return Err(invalid());
        }
        self.dispatch(
            "type",
            ticket,
            json!({"text":text,"revision":geometry.revision}),
        )
    }

    /// Replace the focused editor's contents in one ticketed operation.
    /// Use up to 512 UTF-8 bytes. LF requires a multiline text view.
    /// The app may reject or reformat the edit. Observe its state separately.
    pub fn fill(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        text: &str,
    ) -> Result<Submission<Dispatch>> {
        if !geometry.valid() || text.len() > 512 {
            return Err(invalid());
        }
        self.dispatch(
            "fill",
            ticket,
            json!({"text":text,"revision":geometry.revision}),
        )
    }

    /// Clear only the focused editor. This is the same intent as an empty fill.
    pub fn clear(&mut self, ticket: &str, geometry: &Geometry) -> Result<Submission<Dispatch>> {
        self.fill(ticket, geometry, "")
    }

    /// Dispatch one editing action using the observed geometry. An unadvertised
    /// extension returns `unsupported` before submission, leaving the ticket
    /// unused. Read the app again to establish the resulting state.
    pub fn key(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        key: EditKey,
    ) -> Result<Submission<Dispatch>> {
        if !geometry.valid() {
            return Err(invalid());
        }
        self.dispatch(
            "key",
            ticket,
            json!({"key":key,"revision":geometry.revision}),
        )
    }

    /// Both endpoints use the same snapshot's logical points.
    pub fn swipe(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        (x, y): (f64, f64),
        (to_x, to_y): (f64, f64),
        ms: u64,
    ) -> Result<Submission<Dispatch>> {
        geometry.check_point(x, y)?;
        geometry.check_point(to_x, to_y)?;
        if !(50..=4000).contains(&ms) {
            return Err(invalid());
        }
        self.dispatch(
            "swipe",
            ticket,
            json!({
                "x":x, "y":y, "to_x":to_x, "to_y":to_y, "ms":ms, "revision":geometry.revision
            }),
        )
    }

    pub fn long_press(
        &mut self,
        ticket: &str,
        geometry: &Geometry,
        x: f64,
        y: f64,
        ms: u64,
    ) -> Result<Submission<Dispatch>> {
        geometry.check_point(x, y)?;
        if !(50..=4000).contains(&ms) {
            return Err(invalid());
        }
        self.dispatch(
            "long_press",
            ticket,
            json!({"x":x,"y":y,"ms":ms,"revision":geometry.revision}),
        )
    }

    /// Returns None for a legacy engine that omits the grant hint.
    /// The engine still authorizes every individual command.
    pub fn can_drive(&self) -> Result<Option<bool>> {
        self.hello
            .get("can_drive")
            .map(|v| v.as_bool().ok_or_else(malformed))
            .transpose()
    }

    /// An absent declaration does not prove that a rotation will succeed.
    pub fn supports_orientation(&self, orientation: Orientation) -> Result<Option<bool>> {
        orientation.supported(&self.hello)
    }

    /// Request an axis. Read the new surface before reusing coordinates.
    pub fn rotate(
        &mut self,
        ticket: &str,
        orientation: Orientation,
    ) -> Result<Submission<Dispatch>> {
        if self.can_drive()? == Some(false) {
            return Err(ClientError("denied".into()));
        }
        if self.supports_orientation(orientation)? == Some(false) {
            return Err(ClientError("unsupported".into()));
        }
        self.dispatch("rotate", ticket, json!({"orientation":orientation}))
    }

    pub fn look(&mut self) -> Result<Look> {
        let look: Look = decode(self.call("look", "", json!({}))?)?;
        if !look.geometry.valid() || look.scale <= 0.0 || look.size.iter().any(|&d| d <= 0.0) {
            return Err(malformed());
        }
        Ok(look)
    }

    pub fn appearance(&mut self, ticket: &str, value: Appearance) -> Result<Submission<Dispatch>> {
        self.dispatch("appearance", ticket, json!({"value":value}))
    }

    pub fn text_size(&mut self, ticket: &str, value: TextSize) -> Result<Submission<Dispatch>> {
        self.dispatch("text_size", ticket, json!({"value":value}))
    }

    pub fn permissions(&mut self) -> Result<Permissions> {
        let required = supports_location_services(&self.hello)?;
        Permissions::from_reply(self.call("permissions", "", json!({}))?, required)
    }

    pub fn permission(
        &mut self,
        ticket: &str,
        name: Permission,
        value: PermissionState,
    ) -> Result<Submission<Dispatch>> {
        if !name.accepts(value) {
            return Err(invalid());
        }
        self.dispatch("permission", ticket, json!({"name":name,"value":value}))
    }

    /// Toggle simulated services for this generation. Disabling clears the fix
    /// and preserves the app's permission. Resolve any location sheet first.
    pub fn location_services(
        &mut self,
        ticket: &str,
        enabled: bool,
    ) -> Result<Submission<Dispatch>> {
        if !supports_location_services(&self.hello)? {
            return Err(ClientError("unsupported".into()));
        }
        if self.can_drive()? == Some(false) {
            return Err(ClientError("denied".into()));
        }
        self.dispatch("location", ticket, json!({"enabled":enabled}))
    }

    /// Supply a new fix. A disabled service rejects coordinates without caching them.
    pub fn location(&mut self, ticket: &str, lat: f64, lon: f64) -> Result<Submission<Dispatch>> {
        if !(-90.0..=90.0).contains(&lat) || !(-180.0..=180.0).contains(&lon) {
            return Err(invalid());
        }
        self.dispatch("location", ticket, json!({"lat":lat,"lon":lon}))
    }

    pub fn open(&mut self, ticket: &str, url: &str) -> Result<Submission<Dispatch>> {
        validate_link(url)?;
        self.dispatch("open", ticket, json!({"url":url}))
    }

    pub fn clipboard(&mut self) -> Result<Clipboard> {
        let clip: Clipboard = decode(self.call("clipboard", "", json!({}))?)?;
        if !clip.geometry.valid() || !valid_text(&clip.text, 8192) {
            return Err(malformed());
        }
        Ok(clip)
    }

    pub fn set_clipboard(&mut self, ticket: &str, text: &str) -> Result<Submission<Dispatch>> {
        if !valid_text(text, 8192) {
            return Err(invalid());
        }
        self.dispatch("set_clipboard", ticket, json!({"text":text}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Client, Pipe, Target, credential};

    #[test]
    fn edit_key_wire_names_match_the_engine_offer() {
        let names = json!([
            "select_all",
            "return",
            "delete_backward",
            "copy",
            "cut",
            "paste",
            "move_left",
            "move_right",
            "select_left",
            "select_right"
        ]);
        assert_eq!(json!(EditKey::ALL), names);
        assert_eq!(
            serde_json::from_value::<Vec<EditKey>>(names).unwrap(),
            EditKey::ALL
        );
    }

    #[test]
    fn edit_keys_are_checked_before_any_ticket_is_submitted() {
        let client = Client::new("/usr/bin/true", credential());
        let mut ui = Control {
            pipe: Pipe::open(&client, "control").unwrap(),
            client,
            target: Target {
                instance: "1".repeat(32),
                generation: "2".repeat(32),
            },
            hello: json!({"commands":["key"],"fidelity":{"key":"focused_field"}}),
        };
        // Only a valid submission can reach the disconnected transport.
        ui.pipe.closed = true;
        let ticket = "3".repeat(32);
        let g = Geometry {
            width: 393.,
            height: 852.,
            revision: 12,
        };
        for &key in EditKey::ALL {
            let expected = match key {
                EditKey::SelectAll | EditKey::Return | EditKey::DeleteBackward => "disconnected",
                _ => "unsupported",
            };
            assert_eq!(ui.key(&ticket, &g, key).unwrap_err().0, expected);
        }
        ui.hello["edit_keys"] = json!([
            "select_all",
            "return",
            "delete_backward",
            "copy",
            "future_v2"
        ]);
        assert_eq!(
            ui.key(&ticket, &g, EditKey::Cut).unwrap_err().0,
            "unsupported"
        );
        assert_eq!(
            ui.key(&ticket, &g, EditKey::Copy).unwrap_err().0,
            "disconnected"
        );
        let args = json!({"key":"paste","revision":g.revision});
        assert_eq!(
            ui.call("key", &ticket, args.clone()).unwrap_err().0,
            "unsupported"
        );
        ui.hello["edit_keys"] = json!(EditKey::ALL);
        for &key in EditKey::ALL {
            ui.hello["can_drive"] = false.into();
            assert_eq!(ui.key(&ticket, &g, key).unwrap_err().0, "denied");
            ui.hello["can_drive"] = true.into();
            assert_eq!(ui.key(&ticket, &g, key).unwrap_err().0, "disconnected");
        }
        ui.hello["edit_keys"] = Value::Null;
        assert_eq!(
            ui.key(&ticket, &g, EditKey::Paste).unwrap_err(),
            malformed()
        );
        assert_eq!(ui.call("key", &ticket, args), Err(malformed()));
    }

    #[test]
    fn permission_reports_distinguish_disabled_services_from_legacy_engines() {
        let mut reply = json!({
            "geometry":{"width":393,"height":852,"revision":2},
            "states":{"location":"granted"},"waiting":[],"next":"undetermined"
        });
        let old = Permissions::from_reply(reply.clone(), false).unwrap();
        assert_eq!(old.location_services_enabled, None);
        assert_eq!(
            Permissions::from_reply(reply.clone(), true).unwrap_err(),
            malformed()
        );
        for invalid in [json!(null), json!(0), json!("false")] {
            reply["locationServicesEnabled"] = invalid;
            assert_eq!(
                Permissions::from_reply(reply.clone(), false).unwrap_err(),
                malformed()
            );
        }
        reply["locationServicesEnabled"] = false.into();
        let disabled = Permissions::from_reply(reply, true).unwrap();
        assert_eq!(disabled.location_services_enabled, Some(false));
        assert_eq!(disabled.states["location"], PermissionState::Granted);
    }

    #[test]
    fn orientation_support_distinguishes_old_engines_and_fixed_windows() {
        let fixed = json!({"orientations":["portrait","future"]});
        assert_eq!(Orientation::Portrait.supported(&fixed).unwrap(), Some(true));
        assert_eq!(
            Orientation::Landscape.supported(&fixed).unwrap(),
            Some(false)
        );
        assert_eq!(Orientation::Portrait.supported(&json!({})).unwrap(), None);
        for bad in [
            json!("portrait"),
            json!(["portrait", false]),
            json!([]),
            Value::Null,
        ] {
            assert!(
                Orientation::Landscape
                    .supported(&json!({"orientations":bad}))
                    .is_err()
            );
        }
    }

    #[test]
    fn simulated_state_is_distinct_from_host_observations() {
        assert_eq!(json!(AppState::Foreground), "foreground");
        assert_eq!(json!(AppState::Background), "background");
        let reply = json!({
            "geometry":{"width":393,"height":852,"revision":1},
            "state":"background","simulated":true,"processSuspended":false,
            "hostApplicationState":"active","hostSceneState":"unattached","future":true
        });
        let lifecycle = Lifecycle::from_reply(reply.clone()).unwrap();
        assert_eq!(lifecycle.state, AppState::Background);
        assert_eq!(lifecycle.host_application_state, HostState::Active);
        assert_eq!(lifecycle.host_scene_state, HostState::Unattached);
        for (field, invalid) in [
            ("state", json!("active")),
            ("simulated", json!(false)),
            ("processSuspended", json!(true)),
            ("hostApplicationState", json!("unattached")),
            ("hostSceneState", json!(null)),
            ("geometry", json!({})),
        ] {
            let mut bad = reply.clone();
            bad[field] = invalid;
            assert_eq!(Lifecycle::from_reply(bad).unwrap_err(), malformed());
        }
    }

    #[test]
    fn partial_traffic_reports_require_consistent_counts_and_omit_request_details() {
        let reply = json!({
            "geometry":{"width":393,"height":852,"revision":1},
            "partial":true,"available":true,"started":6,"in_flight":2,"completed":4,
            "failed":1,"http_responses":3,"http_errors":2,
            "bytes_received":1200,"bytes_sent":80,"duration_ms":350,
            "future":"private-value"
        });
        let traffic = Traffic::from_reply(reply.clone()).unwrap();
        assert_eq!(traffic.failed, 1);
        assert_eq!(traffic.http_errors, 2);
        assert!(!format!("{traffic:?}").contains("private-value"));
        for (field, invalid) in [
            ("partial", json!(false)),
            ("available", json!(null)),
            ("started", json!(4)),
            ("in_flight", json!(u64::MAX)),
            ("failed", json!(5)),
            ("http_responses", json!(5)),
            ("http_errors", json!(4)),
            ("bytes_sent", json!(-1)),
            ("duration_ms", json!(1.5)),
        ] {
            let mut bad = reply.clone();
            bad[field] = invalid;
            assert_eq!(Traffic::from_reply(bad).unwrap_err(), malformed());
        }
    }

    #[test]
    fn geometry_decodes_old_and_extended_window_observations() {
        let mut reply = json!({"geometry":{
            "width":393,"height":852,"revision":12,"scale":3,"orientation":1,"future":true
        },"sequence":1});
        assert!(Surface::from_reply(reply.clone()).unwrap().visual.is_none());
        reply["geometry"]["visual"] = json!({
            "idiom":"phone", "horizontal":"compact", "vertical":"regular",
            "safeArea":{"top":59,"left":0,"bottom":34,"right":0},
            "titlebar":"hidden", "bodyPointSize":17, "statusBarHeight":59, "future":true
        });
        let screen = Surface::from_reply(reply.clone()).unwrap();
        assert_eq!(screen.geometry.revision, 12);
        let visual = screen.visual.unwrap();
        assert_eq!(visual.safe_area.top, 59.);
        assert_eq!(visual.status_bar_style, None);
        reply["geometry"]["visual"]["statusBarVisible"] = true.into();
        for (name, expected) in [
            ("automatic", StatusBarStyle::Automatic),
            ("light", StatusBarStyle::Light),
            ("dark", StatusBarStyle::Dark),
            ("future", StatusBarStyle::Unknown),
        ] {
            reply["geometry"]["visual"]["statusBarStyle"] = name.into();
            let traits = Surface::from_reply(reply.clone()).unwrap().visual.unwrap();
            assert_eq!(traits.status_bar_style, Some(expected));
        }
        reply["geometry"]["visual"]["statusBarStyle"] = json!(12);
        assert_eq!(Surface::from_reply(reply.clone()).unwrap_err(), malformed());
        reply["geometry"]["visual"]["statusBarStyle"] = "automatic".into();
        reply["geometry"]["scale"] = 0.into();
        assert_eq!(Surface::from_reply(reply).unwrap_err(), malformed());
        assert_eq!(Surface::from_reply(json!(null)).unwrap_err(), malformed());
    }

    #[test]
    fn launch_options_distinguish_omission_from_explicit_false() {
        let path = Path::new("Example.app");
        let build = "2".repeat(64);
        let legacy = LaunchOptions::default().args(path, &build).unwrap();
        assert_eq!(legacy, json!({"path":"Example.app", "build":build}));
        for enabled in [false, true] {
            let options = LaunchOptions {
                capture_announcements: Some(enabled),
                ..Default::default()
            };
            assert_eq!(
                options.args(path, &build).unwrap(),
                json!({"path":"Example.app", "build":build, "capture_announcements":enabled})
            );
        }
        let mut camera = LaunchOptions {
            synthetic_camera: Some(true),
            ..Default::default()
        };
        assert!(camera.args(path, &build).is_ok());
        camera.offline = Some(false);
        assert!(camera.args(path, &build).is_ok());
        camera.offline = Some(true);
        assert_eq!(camera.args(path, &build).unwrap()["synthetic_camera"], true);
        camera.synthetic_camera = Some(false);
        camera.offline = None;
        assert_eq!(
            camera.args(path, &build).unwrap()["synthetic_camera"],
            false
        );
        let mut mic = LaunchOptions {
            synthetic_microphone: Some(true),
            ..Default::default()
        };
        for offline in [None, Some(false)] {
            mic.offline = offline;
            assert!(mic.args(path, &build).is_ok());
        }
        mic.synthetic_microphone = Some(false);
        assert_eq!(
            mic.args(path, &build).unwrap()["synthetic_microphone"],
            false
        );
        mic.offline = Some(true);
        mic.synthetic_microphone = Some(true);
        mic.synthetic_camera = Some(true);
        assert_eq!(
            mic.args(path, &build).unwrap(),
            json!({
                "path":"Example.app","build":build,"offline":true,
                "synthetic_microphone":true,"synthetic_camera":true
            })
        );
        for (name, profile) in [
            ("iphone-17-pro", PhoneProfile::Phone17Pro),
            ("iphone-15-pro", PhoneProfile::Phone15Pro),
            ("iphone-compact", PhoneProfile::PhoneCompact),
            ("iphone-large", PhoneProfile::PhoneLarge),
            ("ipad-11", PhoneProfile::Pad11),
        ] {
            assert_eq!(name.parse(), Ok(profile));
            assert_eq!(profile.is_tablet(), name == "ipad-11");
            let opts = LaunchOptions {
                profile: Some(profile),
                offline: Some(false),
                ..Default::default()
            };
            assert_eq!(
                opts.args(path, &build).unwrap(),
                json!({
                    "path":"Example.app","build":build,"profile":name,"offline":false
                })
            );
        }
        assert_eq!(PhoneProfile::default(), PhoneProfile::Phone17Pro);
        for name in ["unknown", "ipad", "ipad-11 ", "iphone-compact@3x"] {
            assert_eq!(name.parse::<PhoneProfile>(), Err(invalid()));
        }
        for (offline, port) in [(None, 8080), (Some(false), 8080), (Some(true), 0)] {
            let options = LaunchOptions {
                offline,
                loopback_port: Some(port),
                ..Default::default()
            };
            assert_eq!(options.args(path, &build), Err(invalid()));
        }
        let options = LaunchOptions {
            offline: Some(true),
            loopback_port: Some(8080),
            ..Default::default()
        };
        assert_eq!(
            options.args(path, &build).unwrap(),
            json!({
                "path":"Example.app","build":build,"offline":true,"loopback_port":8080
            })
        );
    }

    #[test]
    fn enum_values_and_permission_combinations_match_the_protocol() {
        assert_eq!(
            json!(PointerPhase::Begin { tap_count: 2 }),
            json!({"phase":"begin","tap_count":2})
        );
        for (phase, name) in [
            (PointerPhase::Move, "move"),
            (PointerPhase::End, "end"),
            (PointerPhase::Cancel, "cancel"),
        ] {
            assert_eq!(json!(phase), json!({"phase":name}));
        }
        assert_eq!(json!(Permission::All), "*");
        assert_eq!(json!(Permission::PhotosAdd), "photos-add");
        assert_eq!(
            json!(PermissionState::GrantedApproximate),
            "granted_approximate"
        );
        assert_eq!(json!(Appearance::System), "system");
        assert_eq!(json!(TextSize::ExtraSmall), "XS");
        assert_eq!(
            json!(TextSize::AccessibilityExtraExtraExtraLarge),
            "AccessibilityXXXL"
        );
        assert!(Permission::Photos.accepts(PermissionState::Limited));
        assert!(!Permission::PhotosAdd.accepts(PermissionState::Limited));
        assert!(Permission::Location.accepts(PermissionState::Once));
        assert!(!Permission::All.accepts(PermissionState::Always));
        assert!(Permission::Notifications.accepts(PermissionState::Provisional));
        assert!(!Permission::Tracking.accepts(PermissionState::Provisional));
    }

    #[test]
    fn local_checks_precede_negotiation_and_never_echo_sensitive_fields() {
        // Without any advertised commands the only possible peer-independent
        // success here is passing validation and reaching negotiation.
        let client = Client::new("/usr/bin/true", credential());
        let mut ui = Control {
            pipe: Pipe::open(&client, "control").unwrap(),
            client,
            target: Target {
                instance: "1".repeat(32),
                generation: "2".repeat(32),
            },
            hello: json!({"commands":[]}),
        };
        let ticket = &"3".repeat(32);
        let g = Geometry {
            width: 393.0,
            height: 852.0,
            revision: 12,
        };
        let negotiated = ClientError("unknown_command".into());
        let set_bold = |control: &mut Control| {
            control.set_display_setting(
                ticket,
                crate::DisplaySetting::BoldText,
                crate::SettingValue::On,
            )
        };
        assert_eq!(ui.display_settings().unwrap_err().0, "unsupported");
        assert_eq!(set_bold(&mut ui).unwrap_err().0, "unsupported");
        ui.hello = json!({"commands":["look","display_setting"],"fidelity":{"display_setting":"simulated"},"can_drive":false});
        assert_eq!(set_bold(&mut ui).unwrap_err().0, "denied");
        let set_voice = |control: &mut Control, ticket: &str| {
            control.set_accessibility_setting(
                ticket,
                crate::AccessibilitySetting::VoiceOver,
                crate::SettingValue::On,
            )
        };
        assert_eq!(ui.accessibility_settings().unwrap_err().0, "unsupported");
        assert_eq!(set_voice(&mut ui, ticket).unwrap_err().0, "unsupported");
        ui.hello = json!({"commands":["look","accessibility_setting"],
            "fidelity":{"accessibility_setting":"simulated"}});
        assert_eq!(set_bold(&mut ui).unwrap_err().0, "unsupported");
        assert_eq!(set_voice(&mut ui, ticket).unwrap_err().0, "denied");
        ui.hello["can_drive"] = false.into();
        assert_eq!(set_voice(&mut ui, ticket).unwrap_err().0, "denied");
        ui.hello["can_drive"] = true.into();
        assert_eq!(set_voice(&mut ui, "").unwrap_err(), invalid());
        assert_eq!(set_voice(&mut ui, "bad").unwrap_err(), invalid());
        assert_eq!(
            ui.call(
                "accessibility_setting",
                ticket,
                json!({"name":"bold_text","value":"on"})
            ),
            Err(invalid())
        );
        ui.hello["fidelity"]["accessibility_setting"] = "native".into();
        assert_eq!(set_voice(&mut ui, ticket).unwrap_err(), malformed());
        ui.hello = json!({"commands":[]});
        assert_eq!(ui.announcements(0, 16).unwrap_err().0, "unsupported");
        assert_eq!(ui.announcements(0, 0).unwrap_err(), invalid());
        assert_eq!(ui.announcements(0, 17).unwrap_err(), invalid());
        assert_eq!(ui.call("announcements", ticket, json!({})), Err(invalid()));
        ui.hello = json!({"commands":["announcements"],"capture_announcements":true,
            "fidelity":{"announcements":"partial"}});
        assert_eq!(ui.announcements(0, 16).unwrap_err().0, "denied");
        ui.hello["can_drive"] = false.into();
        assert_eq!(ui.announcements(0, 16).unwrap_err().0, "denied");
        assert_eq!(
            ui.call("announcements", "", json!({})).unwrap_err().0,
            "denied"
        );
        ui.hello["can_drive"] = "true".into();
        assert_eq!(ui.announcements(0, 16).unwrap_err(), malformed());
        ui.hello = json!({"commands":[]});
        assert_eq!(ui.console(0, 64).unwrap_err().0, "unsupported");
        assert_eq!(ui.console(0, 65).unwrap_err(), invalid());
        assert_eq!(ui.call("console", ticket, json!({})), Err(invalid()));
        ui.hello = json!({"commands":["console"],"console_level":"debug","can_drive":false});
        assert_eq!(ui.console(0, 64).unwrap_err().0, "denied");
        assert_eq!(ui.call("console", "", json!({})).unwrap_err().0, "denied");
        ui.hello = json!({"commands":["console"],"console_level":"debug"});
        assert_eq!(ui.console(0, 64).unwrap_err().0, "denied");
        ui.hello = json!({"commands":[]});
        let id = pointer_id();
        assert!(crate::wire::is_hex(&id, 32));
        for tap_count in [0, 1, 2, 3] {
            let begin = PointerPhase::Begin { tap_count };
            let error = ui.pointer(ticket, &g, &id, begin, 1., 2.).unwrap_err();
            if matches!(tap_count, 1 | 2) {
                assert_eq!(error, negotiated);
            } else {
                assert_eq!(error, invalid());
            }
        }
        for bad in ["", &"A".repeat(32), &"1".repeat(31), &"g".repeat(32)] {
            assert_eq!(
                ui.pointer(ticket, &g, bad, PointerPhase::Move, 1., 2.)
                    .unwrap_err(),
                invalid()
            );
        }
        assert_eq!(
            ui.pointer(ticket, &g, &id, PointerPhase::End, g.width, 2.)
                .unwrap_err()
                .0,
            "outside_surface"
        );
        assert_eq!(ui.camera().unwrap_err().0, "unsupported");
        assert_eq!(
            ui.camera_source(ticket, 1, None).unwrap_err().0,
            "unsupported"
        );
        assert_eq!(ui.camera_source(ticket, 3, None).unwrap_err(), invalid());
        assert_eq!(
            ui.camera_source(ticket, 1, Some("")).unwrap_err(),
            invalid()
        );
        ui.hello = json!({"commands":["camera","camera_source"],"synthetic_camera":true,
            "offline":true,"can_drive":false});
        assert_eq!(ui.camera_source(ticket, 2, None).unwrap_err().0, "denied");
        ui.hello = json!({"commands":[]});
        for (key, value) in [
            (EditKey::SelectAll, "select_all"),
            (EditKey::Return, "return"),
            (EditKey::DeleteBackward, "delete_backward"),
        ] {
            assert_eq!(json!(key), value);
            assert_eq!(ui.key(ticket, &g, key).unwrap_err(), negotiated);
            let invalid_geometry = Geometry { width: 0., ..g };
            assert_eq!(
                ui.key(ticket, &invalid_geometry, key).unwrap_err(),
                invalid()
            );
        }
        for text in ["", "hidden\0value", &"é".repeat(257)] {
            assert_eq!(ui.type_text(ticket, &g, text).unwrap_err(), invalid());
        }
        for text in ["", "one\ntwo", "👩🏽‍💻", &"é".repeat(256)] {
            assert_eq!(ui.fill(ticket, &g, text).unwrap_err(), negotiated);
        }
        assert_eq!(ui.clear(ticket, &g).unwrap_err(), negotiated);
        for text in ["\0", "\u{8}", "\r", "\t", "\u{2028}", &"é".repeat(257)] {
            assert_eq!(ui.fill(ticket, &g, text).unwrap_err(), invalid());
        }
        assert_eq!(
            ui.clear(ticket, &Geometry { width: 0., ..g }).unwrap_err(),
            invalid()
        );
        ui.hello = json!({"commands":["fill"],"can_drive":false});
        assert_eq!(ui.fill(ticket, &g, "x").unwrap_err().0, "denied");
        assert_eq!(ui.clear(ticket, &g).unwrap_err().0, "denied");
        ui.hello = json!({"commands":[]});
        assert_eq!(
            ui.type_text(ticket, &g, &"é".repeat(256)).unwrap_err(),
            negotiated
        );
        assert_eq!(
            ui.set_clipboard(ticket, &"é".repeat(4097)).unwrap_err(),
            invalid()
        );
        assert_eq!(
            ui.set_clipboard(ticket, &"é".repeat(4096)).unwrap_err(),
            negotiated
        );
        assert_eq!(ui.set_clipboard(ticket, "").unwrap_err(), negotiated);
        for bad in [
            "no-scheme",
            "0invalid:x",
            "test://secret@host/",
            "test:\nvalue",
            &"a".repeat(2049),
        ] {
            assert_eq!(ui.open(ticket, bad).unwrap_err(), invalid());
        }
        for external in ["FiLe://local", "https://example.org", "app-settings:"] {
            assert_eq!(ui.open(ticket, external).unwrap_err().0, "unsupported");
        }
        assert_eq!(
            ui.open(ticket, "app+test://local/show?next=a@b")
                .unwrap_err(),
            negotiated
        );
        for (lat, lon) in [
            (0., 180.1),
            (f64::NAN, 0.),
            (-90.1, 0.),
            (0., f64::INFINITY),
        ] {
            assert_eq!(ui.location(ticket, lat, lon).unwrap_err(), invalid());
        }
        assert_eq!(ui.location(ticket, 90., -180.).unwrap_err(), negotiated);
        assert_eq!(
            ui.location_services(ticket, true).unwrap_err().0,
            "unsupported"
        );
        ui.hello["supports_location_services"] = false.into();
        assert_eq!(
            ui.location_services(ticket, false).unwrap_err().0,
            "unsupported"
        );
        ui.hello["supports_location_services"] = json!("true");
        assert_eq!(ui.location_services(ticket, true).unwrap_err(), malformed());
        ui.hello["supports_location_services"] = true.into();
        assert_eq!(ui.location_services(ticket, false).unwrap_err(), negotiated);
        for ms in [49, 4001] {
            assert_eq!(
                ui.swipe(ticket, &g, (0., 0.), (1., 2.), ms).unwrap_err(),
                invalid()
            );
            assert_eq!(
                ui.long_press(ticket, &g, 1., 2., ms).unwrap_err(),
                invalid()
            );
        }
        for ms in [50, 4000] {
            assert_eq!(
                ui.long_press(ticket, &g, 0., 0., ms).unwrap_err(),
                negotiated
            );
        }
        for bad in [
            (393., 1.),
            (1., 852.),
            (-1., 1.),
            (f64::NAN, 0.),
            (0., f64::INFINITY),
        ] {
            assert_eq!(
                ui.swipe(ticket, &g, (0., 0.), bad, 50).unwrap_err().0,
                "outside_surface"
            );
            assert_eq!(
                ui.swipe(ticket, &g, bad, (0., 0.), 50).unwrap_err().0,
                "outside_surface"
            );
        }
        for scale in [0, 4] {
            assert!(matches!(ui.capture_at_scale(scale), Err(e) if e == invalid()));
        }
        let clipboard: Clipboard = decode(json!({"text":"sensitive","geometry":{
            "width":390,"height":844,"revision":1}, "future":12}))
        .unwrap();
        assert!(!format!("{clipboard:?}").contains("sensitive"));
    }
}
