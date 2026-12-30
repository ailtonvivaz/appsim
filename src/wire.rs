//! Framing shared by the engine and its clients. No state or OS process access.
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};

/// Zero removes the drawing limit. Lower rates can make input feedback
/// and navigation noticeably lag behind a real device.
pub fn app_rate(value: &Value) -> Result<u8> {
    match value.as_u64() {
        Some(n @ (0 | 30..=60)) => Ok(n as u8),
        _ => Err(Error("invalid_request")),
    }
}

pub const REQUEST_LIMIT: usize = 64 * 1024;
pub const JSON_LIMIT: usize = 4 * 1024 * 1024;
pub const IMAGE_LIMIT: usize = 16 * 1024 * 1024;
pub const IMAGE_CHUNK: usize = 64 * 1024;
pub const MAX_TIMEOUT: u64 = 5_000;

/// The bridge, supervisor and agent use the same list for admission,
/// permission checks, receipt persistence and recovery from a lost reply.
pub const LIVE_READS: &[&str] = &[
    "hello",
    "geometry",
    "tree",
    "hit_test",
    "shot",
    "stream",
    "stream_status",
    "stream_rate",
    "app_rate",
    "notification_status",
    "settle",
    "look",
    "permissions",
    "clipboard",
    "lifecycle",
    "traffic",
    "camera",
    "microphone",
    "console",
    "announcements",
    "biometrics",
    "regional_clock",
    "motion",
    "bluetooth",
    "user_notifications",
    "sample_libraries",
    "diagnostics",
    "diagnostic_logs",
    "network_flows",
    "network_flow",
    "audio_output",
    "audio_samples",
    "metro",
];
pub const LIVE_MUTATIONS: &[&str] = &[
    "touch",
    "adjust",
    "double_tap",
    "multi_touch",
    "pointer",
    "rotate",
    "type",
    "fill",
    "key",
    "swipe",
    "long_press",
    "appearance",
    "text_size",
    "display_setting",
    "accessibility_setting",
    "permission",
    "location",
    "open",
    "set_clipboard",
    "app_state",
    "background_notification",
    "camera_source",
    "microphone_source",
    "biometric_enrollment",
    "biometric_response",
    "set_regional_clock",
    "set_motion",
    "shake",
    "set_bluetooth",
    "deliver_notification",
    "respond_notification",
    "metro_reload",
];

/// Build the exact data-only payload size before it crosses the control
/// boundary. No caller can supply a system alert, badge or sound in aps.
pub fn background_notification(args: &Value) -> Result<()> {
    let invalid = Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    let data = fields
        .get("data")
        .and_then(Value::as_object)
        .ok_or(invalid)?;
    if fields.len() != 1 || data.len() > 64 {
        return Err(invalid);
    }
    for (key, value) in data {
        if key.is_empty()
            || key.len() > 128
            || key == "aps"
            || key.chars().any(char::is_control)
            || !value
                .as_str()
                .is_some_and(|s| s.len() <= 4096 && !s.contains('\0'))
        {
            return Err(invalid);
        }
    }
    let mut payload = data.clone();
    payload.insert("aps".into(), json!({"content-available":1}));
    if serde_json::to_vec(&payload).map_err(|_| invalid)?.len() > 4096 {
        return Err(invalid);
    }
    Ok(())
}

/// A target token is only meaningful at the observed logical point and
/// geometry revision. Never substitute a label, identifier or tree index.
pub fn adjust(args: &Value) -> Result<()> {
    let invalid = Error("invalid_request");
    if args.as_object().is_none_or(|fields| fields.len() != 5)
        || args["revision"].as_u64().is_none()
        || !args["target"].as_str().is_some_and(|s| is_hex(s, 64))
        || !args["direction"].is_string()
        || crate::Adjustment::deserialize(&args["direction"]).is_err()
    {
        return Err(invalid);
    }
    let x = args["x"].as_f64().ok_or(invalid)?;
    let y = args["y"].as_f64().ok_or(invalid)?;
    if !(0.0..65536.0).contains(&x) || !(0.0..65536.0).contains(&y) {
        return Err(Error("outside_surface"));
    }
    Ok(())
}

/// An empty replacement clears the focused editor. LF is permitted here so
/// the native adapter can accept it only on a multiline editor. Reject C0,
/// DEL, C1 and line separators without excluding emoji joiners.
pub fn fill(args: &Value) -> Result<()> {
    let invalid = Error("invalid_request");
    let text = args["text"].as_str().ok_or(invalid)?;
    if args.as_object().is_none_or(|fields| fields.len() != 2)
        || args["revision"].as_u64().is_none()
        || text.len() > 512
        || text
            .chars()
            .any(|c| (c != '\n' && c.is_control()) || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Err(invalid);
    }
    Ok(())
}

pub fn display_setting(args: &Value) -> Result<()> {
    setting::<crate::DisplaySetting>(args)
}

pub fn accessibility_setting(args: &Value) -> Result<()> {
    setting::<crate::AccessibilitySetting>(args)
}

/// Require two strings. Serde unit enums can also accept map encodings.
fn setting<Name: DeserializeOwned>(args: &Value) -> Result<()> {
    if args.as_object().is_some_and(|map| map.len() == 2)
        && args["name"].is_string()
        && args["value"].is_string()
        && Name::deserialize(&args["name"]).is_ok()
        && crate::SettingValue::deserialize(&args["value"]).is_ok()
    {
        Ok(())
    } else {
        Err(Error("invalid_request"))
    }
}

/// Only a cursor and a bounded page size may cross a capture read boundary.
pub fn console_query(args: &Value) -> Result<(u64, u8)> {
    page_query(args, 64)
}

pub fn announcement_query(args: &Value) -> Result<(u64, u8)> {
    page_query(args, 16)
}

fn page_query(args: &Value, maximum: u8) -> Result<(u64, u8)> {
    let invalid = Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    if !fields
        .keys()
        .all(|k| matches!(k.as_str(), "after" | "limit"))
    {
        return Err(invalid);
    }
    let number = |name: &str, default| {
        fields
            .get(name)
            .map_or(Ok(default), |v| v.as_u64().ok_or(invalid))
    };
    let limit = number("limit", u64::from(maximum))?;
    if !(1..=u64::from(maximum)).contains(&limit) {
        return Err(invalid);
    }
    Ok((number("after", 0)?, limit as u8))
}

/// Both opt-in capture rings assign contiguous IDs and evict only a prefix.
/// Bound and validate a snapshot before decoding any individual payload.
pub(crate) fn capture_entries(
    page: &Value,
    after: u64,
    limit: u8,
    maximum: u8,
    capacity: u64,
) -> Result<&[Value]> {
    let invalid = Error("invalid_response");
    let entries = page["entries"].as_array().ok_or(invalid)?;
    let number = |key: &str| page[key].as_u64().ok_or(invalid);
    let oldest = number("oldest")?;
    let next = number("next")?;
    let evicted = number("overwritten")?
        .checked_add(number("expired")?)
        .ok_or(invalid)?;
    let more = page["more"].as_bool().ok_or(invalid)?;
    if !(1..=maximum).contains(&limit)
        || entries.len() > usize::from(limit)
        || page["partial"] != true
        || number("sequence")? == 0
        || (oldest != 0 && oldest - 1 != evicted)
        || (more && entries.len() != usize::from(limit))
    {
        return Err(invalid);
    }
    if entries.is_empty() {
        return if next == after && oldest <= after {
            Ok(entries)
        } else {
            Err(invalid)
        };
    }
    let mut cursor = after.max(evicted);
    let first = entries[0]["elapsed_ms"].as_u64().ok_or(invalid)?;
    let mut time = first;
    for entry in entries {
        let id = entry["id"].as_u64().ok_or(invalid)?;
        let elapsed = entry["elapsed_ms"].as_u64().ok_or(invalid)?;
        if cursor.checked_add(1) != Some(id) || elapsed < time {
            return Err(invalid);
        }
        cursor = id;
        time = elapsed;
    }
    if oldest == 0
        || cursor != next
        || cursor - evicted > capacity
        || (more && (cursor == u64::MAX || cursor - evicted == capacity))
        || time - first >= 60_000
    {
        return Err(invalid);
    }
    Ok(entries)
}

/// Source and QR content are transient inputs. Never include either input
/// in diagnostics or a mutation receipt.
pub fn camera_source(source: u64, qr: Option<&str>) -> Result<()> {
    if !matches!(source, 1 | 2)
        || qr.is_some_and(|text| text.is_empty() || text.len() > 256 || text.contains('\0'))
    {
        return Err(Error("invalid_request"));
    }
    Ok(())
}

/// Validate the shared wire representation. The engine also checks the
/// declared schemes on both the source and the prepared application.
pub fn custom_scheme(url: &str) -> Result<&str> {
    let invalid = Error("invalid_request");
    if url.len() > 2048 || url.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(invalid);
    }
    let (scheme, rest) = url.split_once(':').ok_or(invalid)?;
    if !scheme.starts_with(|c: char| c.is_ascii_alphabetic())
        || !scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
        || rest
            .strip_prefix("//")
            .is_some_and(|s| s.split(['/', '?', '#']).next().unwrap_or("").contains('@'))
    {
        return Err(invalid);
    }
    if matches!(
        scheme.to_ascii_lowercase().as_str(),
        "file"
            | "http"
            | "https"
            | "ftp"
            | "data"
            | "javascript"
            | "mailto"
            | "tel"
            | "sms"
            | "facetime"
            | "itms-apps"
            | "app-settings"
    ) {
        return Err(Error("unsupported"));
    }
    let mut chars = rest.bytes();
    while let Some(byte) = chars.next() {
        if byte == b'%'
            && !(chars.next().is_some_and(|x| x.is_ascii_hexdigit())
                && chars.next().is_some_and(|x| x.is_ascii_hexdigit()))
        {
            return Err(invalid);
        }
    }
    Ok(scheme)
}

/// An eligible native slider may supply a transient adjustment token.
/// Both the public tree projection and the typed client use this check.
pub(crate) fn adjustment_target(node: &Value) -> Option<(&str, [f64; 4])> {
    let token = node["adjustment"].as_str().filter(|s| is_hex(s, 64))?;
    if node["role"] != "slider"
        || node.get("webView").is_some()
        || node.get("transitioning").is_some()
        || [
            "web",
            "secure",
            "disabled",
            "covered",
            "offscreen",
            "scrolling",
        ]
        .into_iter()
        .any(|key| node.get(key).is_some_and(|flag| flag != false))
    {
        return None;
    }
    let frame @ [x, y, width, height] = <[f64; 4]>::deserialize(&node["frame"]).ok()?;
    let (right, bottom) = (x + width, y + height);
    (right.is_finite() && bottom.is_finite() && right > x && bottom > y).then_some((token, frame))
}

/// A layout group carries its identifier and bounds but no content.
pub fn valid_node(node: &Value) -> bool {
    node["role"].is_string()
        && (node.get("adjustment").is_none() || adjustment_target(node).is_some())
        && node.get("scrolling").is_none_or(Value::is_boolean)
        && node.get("transitioning").is_none()
        && node["frame"]
            .as_array()
            .is_some_and(|frame| frame.len() == 4 && frame.iter().all(Value::is_number))
        && (node["role"] != "container"
            || (node["id"].as_str().is_some_and(|id| !id.is_empty())
                && node.get("label").is_none()
                && node.get("value").is_none()))
}

/// Validate and redact the same projection before computing a revision for
/// either tree command. Web fields never expose values; secure web elements
/// also omit their labels and identifiers.
#[doc(hidden)]
pub fn sanitize_tree(reply: &mut Value, containers: bool) -> bool {
    let Some(partial) = reply["partial"].as_bool() else {
        return false;
    };
    if reply.get("unchanged").is_some_and(|v| v != false)
        || ["scrolling", "transitioning"]
            .iter()
            .any(|key| reply.get(*key).is_some_and(|v| !v.is_boolean()))
    {
        return false;
    }
    let scrolling = reply["scrolling"] == true;
    if let Some(web) = reply.get_mut("web") {
        let (Some(views), Some(observed)) = (web["views"].as_u64(), web["observed"].as_u64())
        else {
            return false;
        };
        if !partial || observed > views.min(4) {
            return false;
        }
        *web = json!({"views":views, "observed":observed});
    }
    let Some(nodes) = reply["nodes"].as_array_mut() else {
        return false;
    };
    // The native walk emits up to 4096 nodes. A web snapshot can append
    // at most 96 projected nodes from each of four views.
    let mut native = 0;
    let mut web_counts = [0; 4];
    for node in nodes {
        if !valid_node(node)
            || (node["scrolling"] == true && !scrolling)
            || (node["role"] == "container" && !containers)
            || node.get("secure").is_some_and(|v| !v.is_boolean())
            || node.get("web").is_some_and(|v| !v.is_boolean())
        {
            return false;
        }
        let secure = node["secure"] == true;
        let web = node["web"] == true;
        if web {
            let Some(index @ 0..=3) = node["webView"].as_u64() else {
                return false;
            };
            let count = &mut web_counts[index as usize];
            *count += 1;
            if !partial || *count > 96 {
                return false;
            }
        } else {
            native += 1;
            if native > 4096 || node.get("webView").is_some() {
                return false;
            }
        }
        if secure || web {
            let Some(fields) = node.as_object_mut() else {
                return false;
            };
            fields.remove("value");
            if secure && web {
                fields.remove("id");
                fields.remove("label");
            }
        }
    }
    true
}

#[doc(hidden)]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HitQuery {
    pub x: f64,
    pub y: f64,
    pub revision: u64,
    #[serde(default)]
    pub containers: bool,
}

impl HitQuery {
    pub fn parse(args: &Value) -> Result<Self> {
        if !args.is_object() {
            return Err(Error("invalid_request"));
        }
        let point = Self::deserialize(args).map_err(|_| Error("invalid_request"))?;
        if !(0.0..65536.0).contains(&point.x) || !(0.0..65536.0).contains(&point.y) {
            return Err(Error("outside_surface"));
        }
        Ok(point)
    }
}

/// Only a clock, never arbitrary app-supplied text in viewer chrome.
pub fn valid_status_time(value: &str) -> bool {
    let Some((hour, minute)) = value.split_once(':') else {
        return false;
    };
    (1..=2).contains(&hour.len())
        && minute.len() == 2
        && hour
            .bytes()
            .chain(minute.bytes())
            .all(|b| b.is_ascii_digit())
        && hour.parse::<u8>().is_ok_and(|h| h < 24)
        && minute.parse::<u8>().is_ok_and(|m| m < 60)
}

pub fn changes_ui(cmd: &str) -> bool {
    LIVE_MUTATIONS.contains(&cmd)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Error(pub &'static str);

pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    pub fn from_peer(name: &str) -> Self {
        const KNOWN: &[&str] = &[
            "invalid_request",
            "incompatible",
            "unknown_command",
            "oversize",
            "denied",
            "expired",
            "busy",
            "conflict",
            "not_found",
            "stale_generation",
            "stale_geometry",
            "stale_target",
            "not_running",
            "not_ready",
            "outside_surface",
            "canceled",
            "deadline",
            "disconnected",
            "ui_stalled",
            "no_surface",
            "no_focus",
            "outcome_unknown",
            "agent_exception",
            "invalid_agent_response",
            "storage_failed",
            "parent_lost",
            "capture_failed",
            "stream_failed",
            "cleanup_blocked",
            "unsupported",
            "unsafe_storage",
            "identity_unavailable",
            "io_failed",
        ];
        Self(
            KNOWN
                .iter()
                .copied()
                .find(|code| *code == name)
                .unwrap_or("engine_failed"),
        )
    }

    pub fn status(self) -> u8 {
        match self.0 {
            "invalid_request" | "invalid_command" | "incompatible" | "unsupported" | "oversize"
            | "invalid_build" | "hello_required" | "unknown_command" => 2,
            "denied" | "expired" | "busy" | "conflict" | "not_found" | "stale_generation"
            | "stale_geometry" | "stale_target" | "not_running" | "not_ready" | "build_changed"
            | "canceled" | "outside_surface" | "no_focus" => 3,
            "deadline" | "disconnected" | "ui_stalled" | "outcome_unknown" => 4,
            _ => 5,
        }
    }
}

impl From<io::Error> for Error {
    fn from(value: io::Error) -> Self {
        use io::ErrorKind::*;
        match value.kind() {
            TimedOut | WouldBlock => Error("deadline"),
            UnexpectedEof | BrokenPipe | ConnectionRefused | ConnectionReset => {
                Error("disconnected")
            }
            _ => Error("io_failed"),
        }
    }
}

impl From<serde_json::Error> for Error {
    fn from(_: serde_json::Error) -> Self {
        Error("invalid_request")
    }
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub v: u8,
    pub id: String,
    pub cmd: String,
    pub auth: String,
    #[serde(default)]
    pub instance: String,
    #[serde(default)]
    pub generation: String,
    #[serde(default)]
    pub ticket: String,
    #[serde(default = "default_timeout")]
    pub timeout_ms: u64,
    #[serde(default = "empty")]
    pub args: Value,
}

fn default_timeout() -> u64 {
    MAX_TIMEOUT
}
fn empty() -> Value {
    json!({})
}

pub fn is_hex(value: &str, length: usize) -> bool {
    value.len() == length
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl Request {
    pub fn validate(&self, live: bool) -> Result<()> {
        if self.v != if live { 2 } else { 1 } {
            return Err(Error("incompatible"));
        }
        if !is_hex(&self.auth, 64)
            || self.id.is_empty()
            || self.id.len() > 128
            || self.cmd.is_empty()
            || self.cmd.len() > 32
            || !self.args.is_object()
            || !(1..=MAX_TIMEOUT).contains(&self.timeout_ms)
        {
            return Err(Error("invalid_request"));
        }
        for field in [&self.instance, &self.generation, &self.ticket] {
            if !field.is_empty() && !is_hex(field, 32) {
                return Err(Error("invalid_request"));
            }
        }
        if self.instance.is_empty() != self.generation.is_empty()
            || (live && self.instance.is_empty())
        {
            return Err(Error("invalid_request"));
        }
        if !live
            && matches!(
                self.cmd.as_str(),
                "inspect" | "reserve" | "operation" | "cancel" | "list" | "launch"
            )
            && !self.instance.is_empty()
        {
            return Err(Error("invalid_request"));
        }
        if live {
            if changes_ui(&self.cmd) == self.ticket.is_empty() {
                return Err(Error("invalid_request"));
            }
        } else if !self.ticket.is_empty()
            && !matches!(
                self.cmd.as_str(),
                "operation"
                    | "cancel"
                    | "launch"
                    | "relaunch"
                    | "clone"
                    | "dispose"
                    | "renew"
                    | "clear_history"
            )
        {
            return Err(Error("invalid_request"));
        }
        Ok(())
    }

    pub fn binding(&self) -> (String, String, String) {
        (
            self.instance.clone(),
            self.generation.clone(),
            self.auth.clone(),
        )
    }

    pub fn fields(&self, allowed: &[&str]) -> Result<()> {
        if self
            .args
            .as_object()
            .is_some_and(|m| m.keys().all(|k| allowed.contains(&k.as_str())))
        {
            Ok(())
        } else {
            Err(Error("invalid_request"))
        }
    }

    pub fn arg(&self, key: &str) -> Result<&str> {
        self.args[key]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or(Error("invalid_request"))
    }
}

pub fn line(input: &mut impl BufRead, max: usize) -> Result<Option<Vec<u8>>> {
    let mut bytes = Vec::new();
    if input.take((max + 1) as u64).read_until(b'\n', &mut bytes)? == 0 {
        return Ok(None);
    }
    if bytes.len() > max {
        return Err(Error("oversize"));
    }
    if bytes.pop() != Some(b'\n') {
        return Err(Error("disconnected"));
    }
    Ok(Some(bytes))
}

pub fn read<T: DeserializeOwned>(input: &mut impl BufRead, limit: usize) -> Result<T> {
    let raw = line(input, limit)?.ok_or(Error("disconnected"))?;
    Ok(serde_json::from_slice(&raw)?)
}

pub fn write<T: Serialize>(out: &mut impl Write, value: &T) -> Result<()> {
    let mut bytes = serde_json::to_vec(value)?;
    bytes.push(b'\n');
    out.write_all(&bytes)?;
    out.flush()?;
    Ok(())
}

/// Read a complete, length-bounded H.264 access unit. Both the bridge and
/// the SDK discard the connection on error. The caller supplies one absolute
/// read deadline and reuses the allocation for the next frame.
#[doc(hidden)]
pub fn read_video_frame(
    input: &mut impl Read,
    header: &mut [u8; 13],
    frame: &mut Vec<u8>,
    first: bool,
) -> Result<(bool, f64)> {
    input.read_exact(header)?;
    let size = u32::from_le_bytes(header[..4].try_into().unwrap()) as usize;
    let timestamp = f64::from_le_bytes(header[5..].try_into().unwrap());
    let keyframe = header[4] == 1;
    if !(5..=IMAGE_LIMIT).contains(&size)
        || header[4] > 1
        || (first && !keyframe)
        || !timestamp.is_finite()
        || timestamp < 0.0
    {
        return Err(Error("stream_failed"));
    }
    frame.clear();
    frame
        .try_reserve_exact(size)
        .map_err(|_| Error("stream_failed"))?;
    frame.resize(size, 0);
    input.read_exact(frame)?;
    if !frame.starts_with(&[0, 0, 0, 1]) {
        return Err(Error("stream_failed"));
    }
    Ok((keyframe, timestamp))
}

pub fn envelope(request: &Request, mut payload: Value) -> Value {
    payload["v"] = request.v.into();
    payload["id"] = request.id.clone().into();
    if !request.ticket.is_empty() {
        payload["ticket"] = request.ticket.clone().into();
    }
    if !request.instance.is_empty() {
        payload["instance"] = request.instance.clone().into();
        payload["generation"] = request.generation.clone().into();
    }
    payload
}

pub fn reply(out: &mut impl Write, request: &Request, mut value: Value) -> Result<()> {
    if request.cmd == "shot" {
        let data = value["data"].take();
        let encoded = data.as_str().ok_or(Error("capture_failed"))?;
        value.as_object_mut().unwrap().remove("data");
        for (index, chunk) in encoded.as_bytes().chunks(IMAGE_CHUNK).enumerate() {
            write(
                out,
                &envelope(
                    request,
                    json!({"index":index,
                "chunk":std::str::from_utf8(chunk).map_err(|_| Error("capture_failed"))?}),
                ),
            )?;
        }
    }
    write(out, &envelope(request, json!({"ok":value})))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fill_requires_one_ticket_and_allows_an_empty_replacement() {
        let mut request: Request = serde_json::from_value(json!({
            "id":"test","v":2,"cmd":"fill","auth":"a".repeat(64),
            "instance":"b".repeat(32),"generation":"c".repeat(32),
            "args":{"text":"","revision":3}
        }))
        .unwrap();
        let invalid = Err(Error("invalid_request"));
        assert_eq!(request.validate(true), invalid);
        request.ticket = "d".repeat(32);
        assert_eq!(request.validate(true), Ok(()));
        assert_eq!(fill(&request.args), Ok(()));
        assert!(!LIVE_READS.contains(&"fill"));
        assert!(!LIVE_MUTATIONS.contains(&"clear"));
        for bad in [
            json!({"text":""}),
            json!({"revision":3}),
            json!({"text":null,"revision":3}),
            json!({"text":false,"revision":3}),
            json!({"text":"","revision":true}),
            json!({"text":"","revision":1.0}),
            json!({"text":"","revision":-1}),
            json!({"text":"","revision":"3"}),
            json!({"text":"","revision":3,"x":1}),
        ] {
            assert_eq!(fill(&bad), invalid);
        }
    }

    #[test]
    fn fill_preserves_graphemes_and_lf_but_never_executes_editing_controls() {
        let check = |text: &str| fill(&json!({"text":text,"revision":1}));
        assert_eq!(check("Café\n👩🏽‍💻"), Ok(()));
        assert_eq!(check(&"é".repeat(256)), Ok(()));
        assert_eq!(
            check(&("é".repeat(256) + "x")),
            Err(Error("invalid_request"))
        );
        for value in (0u32..=31).chain(127..=159).chain([0x2028, 0x2029]) {
            let character = char::from_u32(value).unwrap();
            if character != '\n' {
                assert_eq!(
                    check(&format!("a{character}b")),
                    Err(Error("invalid_request"))
                );
            }
        }
    }

    #[test]
    fn hit_queries_are_read_only_and_require_logical_points() {
        assert!(LIVE_READS.contains(&"hit_test"));
        assert!(!changes_ui("hit_test"));
        let mut request: Request = serde_json::from_value(json!({
            "id":"test","v":2,"cmd":"hit_test","auth":"a".repeat(64),
            "instance":"b".repeat(32),"generation":"c".repeat(32),
            "args":{"x":0,"y":2.25,"revision":3}
        }))
        .unwrap();
        assert_eq!(request.validate(true), Ok(()));
        request.ticket = "d".repeat(32);
        assert_eq!(request.validate(true), Err(Error("invalid_request")));
        let point = HitQuery::parse(&request.args).unwrap();
        assert!(!point.containers);
        assert_eq!((point.x, point.y, point.revision), (0., 2.25, 3));
        for (key, bad) in [
            ("x", json!("0")),
            ("y", json!(false)),
            ("revision", json!(null)),
            ("revision", json!(1.0)),
            ("revision", json!(-1)),
            ("containers", json!(1)),
            ("containers", json!(null)),
            ("since", json!("a".repeat(64))),
        ] {
            let mut args = request.args.clone();
            args[key] = bad;
            assert!(matches!(
                HitQuery::parse(&args),
                Err(Error("invalid_request"))
            ));
        }
        for bad in [json!(-0.01), json!(65536)] {
            request.args["x"] = bad;
            assert!(matches!(
                HitQuery::parse(&request.args),
                Err(Error("outside_surface"))
            ));
        }
    }

    #[test]
    fn capture_reads_have_exclusive_unsigned_cursors_and_bounded_limits() {
        for name in ["console", "announcements"] {
            assert!(LIVE_READS.contains(&name));
            assert!(!changes_ui(name));
        }
        assert_eq!(console_query(&json!({})), Ok((0, 64)));
        assert_eq!(announcement_query(&json!({})), Ok((0, 16)));
        assert_eq!(
            announcement_query(&json!({"limit":17})),
            Err(Error("invalid_request"))
        );
        assert_eq!(console_query(&json!({"limit":17})), Ok((0, 17)));
        let last = json!({"after":u64::MAX,"limit":1});
        assert_eq!(announcement_query(&last), Ok((u64::MAX, 1)));
        assert_eq!(console_query(&last), Ok((u64::MAX, 1)));
        for bad in [
            json!({"limit":0}),
            json!({"limit":65}),
            json!({"limit":true}),
            json!({"limit":null}),
            json!({"limit":1.0}),
            json!({"after":-1}),
            json!({"after":"2"}),
            json!({"after":null}),
            json!({"after":1.0}),
            json!({"filter":"text"}),
            json!([]),
        ] {
            assert_eq!(console_query(&bad), Err(Error("invalid_request")));
            assert_eq!(announcement_query(&bad), Err(Error("invalid_request")));
        }
    }

    #[test]
    fn synthetic_sources_bound_optional_qr_text_in_bytes() {
        assert!(LIVE_READS.contains(&"camera"));
        assert!(!changes_ui("camera"));
        assert!(changes_ui("camera_source"));
        assert_eq!(camera_source(1, None), Ok(()));
        assert_eq!(camera_source(2, Some(&"é".repeat(128))), Ok(()));
        for source in [0, 3, u64::MAX] {
            assert_eq!(camera_source(source, None), Err(Error("invalid_request")));
        }
        for text in ["", "abc\0def", &"é".repeat(129), &"a".repeat(257)] {
            assert_eq!(camera_source(1, Some(text)), Err(Error("invalid_request")));
        }
    }

    #[test]
    fn reject_truncation_and_stop_reading_at_limit() {
        assert_eq!(line(&mut &b"{}"[..], 4), Err(Error("disconnected")));
        let mut bytes = &b"abcdefgh\n"[..];
        assert_eq!(line(&mut bytes, 4), Err(Error("oversize")));
        assert_eq!(bytes, b"fgh\n");
        assert_eq!(line(&mut &b"{}\n"[..], 3).unwrap().unwrap(), b"{}");
    }
}
