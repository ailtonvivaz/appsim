//! Only the dedicated worker reads the injected agent's control stream.
use crate::host;
use appsim::transport::Timed;
use appsim::wire::{self, Error, Request, Result};
use base64::{Engine, engine::general_purpose::STANDARD};
use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, sendmsg};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::io::{BufReader, IoSlice, Read, Write};
use std::mem::MaybeUninit;
use std::os::fd::AsFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

const INVALID: Error = Error("invalid_agent_response");

fn media_path(req: &Request) -> Result<()> {
    let path = req.arg("path")?;
    if !path.starts_with('/')
        || path.len() >= 1024
        || path.contains('\0')
        || path
            .split('/')
            .skip(1)
            .any(|s| matches!(s, "" | "." | ".."))
    {
        return Err(Error("invalid_request"));
    }
    Ok(())
}

// Resolve only after drive authorization and ticket deduplication. Pin the
// private inode and pass bounded bytes, never a path, over the agent channel.
fn media_file(path: &str, png: bool) -> Result<Vec<u8>> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let invalid = Error("invalid_request");
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK)
        .open(path)
        .map_err(|_| invalid)?;
    let stat = file.metadata().map_err(|_| invalid)?;
    let max = 8 * 1024 * 1024;
    if !stat.is_file()
        || stat.uid() != host::uid()
        || stat.mode() & 0o077 != 0
        || stat.nlink() != 1
        || stat.len() > max
    {
        return Err(invalid);
    }
    let mut bytes = Vec::with_capacity(stat.len() as usize);
    file.take(max + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid)?;
    let magic: &[u8] = if png { b"\x89PNG\r\n\x1a\n" } else { b"RIFF" };
    if bytes.len() as u64 != stat.len() || !bytes.starts_with(magic) {
        return Err(invalid);
    }
    Ok(bytes)
}

fn scale(req: &Request) -> Result<()> {
    if req
        .args
        .get("scale")
        .is_some_and(|v| !matches!(v.as_u64(), Some(1..=3)))
    {
        return Err(Error("invalid_request"));
    }
    Ok(())
}

fn permission(name: &str, value: &str) -> bool {
    let known = matches!(
        name,
        "*" | "camera"
            | "microphone"
            | "photos"
            | "photos-add"
            | "contacts"
            | "calendar"
            | "reminders"
            | "location"
            | "motion"
            | "notifications"
            | "tracking"
            | "speech"
    );
    known
        && (matches!(value, "granted" | "denied" | "undetermined")
            || matches!(
                (name, value),
                ("photos" | "contacts" | "calendar", "limited")
                    | ("location", "always" | "once" | "granted_approximate")
                    | ("notifications", "provisional")
            ))
}

/// Clipboard, capture and optional tools can disclose off-screen activity.
/// Keep them driver-only without treating reads as receipt-bearing writes.
pub fn required_access(cmd: &str) -> &'static str {
    if wire::changes_ui(cmd)
        || appsim::tools::command(cmd).is_some()
        || matches!(
            cmd,
            "clipboard" | "console" | "announcements" | "stream_rate" | "app_rate"
        )
    {
        "drive"
    } else {
        "read"
    }
}

pub fn validate(req: &Request) -> Result<()> {
    if let Some(tool) = appsim::tools::command(&req.cmd) {
        return (tool.validate)(&req.cmd, &req.args);
    }
    match req.cmd.as_str() {
        "geometry"
        | "hello"
        | "look"
        | "permissions"
        | "clipboard"
        | "traffic"
        | "lifecycle"
        | "camera"
        | "microphone"
        | "stream_status"
        | "notification_status" => req.fields(&[])?,
        "background_notification" => wire::background_notification(&req.args)?,
        "console" => {
            wire::console_query(&req.args)?;
        }
        "announcements" => {
            wire::announcement_query(&req.args)?;
        }
        "camera_source" if req.args["source"] == "png" => {
            req.fields(&["source", "path"])?;
            media_path(req)?;
        }
        "camera_source" if req.args["source"] == "off" => req.fields(&["source"])?,
        "microphone_source" => match req.arg("source")? {
            "wav" => {
                req.fields(&["source", "path", "repeat"])?;
                media_path(req)?;
                if req.args.get("repeat").is_some_and(|v| !v.is_boolean()) {
                    return Err(Error("invalid_request"));
                }
            }
            "silence" | "off" | "tone" => req.fields(&["source"])?,
            _ => return Err(Error("invalid_request")),
        },
        "camera_source" => {
            req.fields(&["source", "qr"])?;
            let source = req.args["source"]
                .as_u64()
                .ok_or(Error("invalid_request"))?;
            let qr = req.args.get("qr").map(|_| req.arg("qr")).transpose()?;
            wire::camera_source(source, qr)?;
        }
        "app_state" => {
            req.fields(&["value"])?;
            if !matches!(req.arg("value")?, "foreground" | "background") {
                return Err(Error("invalid_request"));
            }
        }
        "shot" => {
            req.fields(&["scale"])?;
            scale(req)?;
        }
        "settle" => {
            req.fields(&["quiet_ms"])?;
            if !req.args["quiet_ms"]
                .as_u64()
                .is_some_and(|ms| (50..=2000).contains(&ms))
            {
                return Err(Error("invalid_request"));
            }
        }
        "tree" => {
            req.fields(&["since", "containers"])?;
            if req.args.get("containers").is_some_and(|v| !v.is_boolean()) {
                return Err(Error("invalid_request"));
            }
            if let Some(since) = req.args.get("since")
                && !since.as_str().is_some_and(|s| wire::is_hex(s, 64))
            {
                return Err(Error("invalid_request"));
            }
        }
        "hit_test" => {
            wire::HitQuery::parse(&req.args)?;
        }
        "adjust" => wire::adjust(&req.args)?,
        "pointer" => {
            req.fields(&["revision", "pointer_id", "phase", "x", "y", "tap_count"])?;
            let valid_taps = match req.arg("phase")? {
                "begin" => matches!(req.args["tap_count"].as_u64(), Some(1 | 2)),
                "move" | "end" | "cancel" => req.args.get("tap_count").is_none(),
                _ => false,
            };
            // Bounds belong to the native contact. An out-of-bounds move
            // must cancel that contact, even for a negative coordinate.
            if !valid_taps
                || !wire::is_hex(req.arg("pointer_id")?, 32)
                || req.args["revision"].as_u64().is_none()
                || !req.args["x"].is_number()
                || !req.args["y"].is_number()
            {
                return Err(Error("invalid_request"));
            }
        }
        "multi_touch" => {
            req.fields(&["points", "ms", "revision"])?;
            let contacts = req.args["points"]
                .as_array()
                .filter(|points| (2..=5).contains(&points.len()))
                .ok_or(Error("invalid_request"))?;
            if req.args["revision"].as_u64().is_none()
                || !req.args["ms"]
                    .as_u64()
                    .is_some_and(|ms| (50..=4000).contains(&ms) && ms < req.timeout_ms)
            {
                return Err(Error("invalid_request"));
            }
            for contact in contacts {
                let fields = contact
                    .as_object()
                    .filter(|fields| fields.len() == 4)
                    .ok_or(Error("invalid_request"))?;
                for key in ["x", "y", "to_x", "to_y"] {
                    let coordinate = fields
                        .get(key)
                        .and_then(Value::as_f64)
                        .ok_or(Error("invalid_request"))?;
                    if !(0.0..65536.0).contains(&coordinate) {
                        return Err(Error("outside_surface"));
                    }
                }
            }
        }
        "touch" | "swipe" | "long_press" | "double_tap" => {
            let coordinates: &[&str] = match req.cmd.as_str() {
                "swipe" => {
                    req.fields(&["x", "y", "to_x", "to_y", "ms", "revision"])?;
                    &["x", "y", "to_x", "to_y"]
                }
                "long_press" => {
                    req.fields(&["x", "y", "ms", "revision"])?;
                    &["x", "y"]
                }
                _ => {
                    req.fields(&["x", "y", "revision"])?;
                    &["x", "y"]
                }
            };
            for &key in coordinates {
                if !req.args[key]
                    .as_f64()
                    .is_some_and(|n| (0.0..65536.0).contains(&n))
                {
                    return Err(Error("outside_surface"));
                }
            }
            if req.args["revision"].as_u64().is_none()
                || (matches!(req.cmd.as_str(), "swipe" | "long_press")
                    && !req.args["ms"]
                        .as_u64()
                        .is_some_and(|ms| (50..=4000).contains(&ms) && ms < req.timeout_ms))
            {
                return Err(Error("invalid_request"));
            }
        }
        "key" => {
            req.fields(&["key", "revision"])?;
            if !req.args["key"].is_string()
                || appsim::EditKey::deserialize(&req.args["key"]).is_err()
                || req.args["revision"].as_u64().is_none()
            {
                return Err(Error("invalid_request"));
            }
        }
        "type" => {
            req.fields(&["text", "revision"])?;
            let value = req.arg("text")?;
            if value.len() > 512 || value.contains('\0') || req.args["revision"].as_u64().is_none()
            {
                return Err(Error("invalid_request"));
            }
        }
        "fill" => wire::fill(&req.args)?,
        "appearance" => {
            req.fields(&["value"])?;
            if !matches!(req.arg("value")?, "light" | "dark" | "system") {
                return Err(Error("invalid_request"));
            }
        }
        "display_setting" => wire::display_setting(&req.args)?,
        "accessibility_setting" => wire::accessibility_setting(&req.args)?,
        "text_size" => {
            req.fields(&["value"])?;
            if !matches!(
                req.arg("value")?,
                "XS" | "S"
                    | "M"
                    | "L"
                    | "XL"
                    | "XXL"
                    | "XXXL"
                    | "AccessibilityM"
                    | "AccessibilityL"
                    | "AccessibilityXL"
                    | "AccessibilityXXL"
                    | "AccessibilityXXXL"
            ) {
                return Err(Error("invalid_request"));
            }
        }
        "permission" => {
            req.fields(&["name", "value"])?;
            if !permission(req.arg("name")?, req.arg("value")?) {
                return Err(Error("invalid_request"));
            }
        }
        "location" if req.args.get("enabled").is_some() => {
            req.fields(&["enabled"])?;
            if !req.args["enabled"].is_boolean() {
                return Err(Error("invalid_request"));
            }
        }
        "location" => {
            req.fields(&["lat", "lon"])?;
            for (name, bound) in [("lat", 90.0), ("lon", 180.0)] {
                if !req.args[name].as_f64().is_some_and(|v| v.abs() <= bound) {
                    return Err(Error("invalid_request"));
                }
            }
        }
        "set_clipboard" => {
            req.fields(&["text"])?;
            if !req.args["text"]
                .as_str()
                .is_some_and(|t| t.len() <= 8192 && !t.contains('\0'))
            {
                return Err(Error("invalid_request"));
            }
        }
        "open" => {
            req.fields(&["url"])?;
            wire::custom_scheme(req.arg("url")?)?;
        }
        "rotate" => {
            req.fields(&["orientation"])?;
            if !matches!(req.arg("orientation")?, "portrait" | "landscape") {
                return Err(Error("invalid_request"));
            }
        }
        "app_rate" => {
            req.fields(&["fps"])?;
            wire::app_rate(&req.args["fps"])?;
        }
        "stream_rate" => {
            req.fields(&["fps"])?;
            if !matches!(req.args["fps"].as_u64(), Some(0..=60)) {
                return Err(Error("invalid_request"));
            }
        }
        "stream" => {
            req.fields(&["fps", "scale"])?;
            scale(req)?;
            if req
                .args
                .get("fps")
                .is_some_and(|v| !v.as_u64().is_some_and(|n| (1..=60).contains(&n)))
            {
                return Err(Error("invalid_request"));
            }
        }
        _ => return Err(Error("unknown_command")),
    }
    Ok(())
}

#[test]
fn edit_keys_require_an_explicit_action_ticket_and_revision() {
    let mut request: Request = serde_json::from_value(json!({
        "v":2, "id":"test", "cmd":"key", "auth":appsim::credential(),
        "instance":"1".repeat(32), "generation":"2".repeat(32),
        "args":{"key":"copy", "revision":3}
    }))
    .unwrap();
    assert_eq!(required_access("key"), "drive");
    assert_eq!(request.validate(true), Err(Error("invalid_request")));
    request.ticket = "3".repeat(32);
    for action in appsim::EditKey::ALL {
        request.args["key"] = json!(action);
        assert_eq!(request.validate(true), Ok(()));
        assert_eq!(validate(&request), Ok(()));
    }
    for (field, value) in [
        ("key", json!("copy_all")),
        ("key", json!("Copy")),
        ("key", json!({"copy":null})),
        ("key", json!(null)),
        ("key", json!(1)),
        ("revision", json!("3")),
        ("revision", json!(-1)),
        ("revision", json!(3.0)),
        ("text", json!("unused")),
    ] {
        let mut invalid = request.clone();
        invalid.args[field] = value;
        assert_eq!(validate(&invalid), Err(Error("invalid_request")));
    }
}

#[test]
fn only_a_correlated_clipboard_action_can_report_a_pre_edit_size_rejection() {
    let pre_edit = Error("clipboard_oversize");
    for (cmd, key, code, sequence, expected) in [
        ("key", "copy", "clipboard_oversize", 1, pre_edit),
        ("key", "paste", "clipboard_oversize", 1, pre_edit),
        ("key", "cut", "clipboard_oversize", 1, pre_edit),
        ("key", "cut", "oversize", 1, Error("oversize")),
        ("key", "select_left", "clipboard_oversize", 1, INVALID),
        ("type", "paste", "clipboard_oversize", 1, INVALID),
        (
            "key",
            "paste",
            "clipboard_oversize",
            2,
            Error("agent_sequence_mismatch"),
        ),
    ] {
        let (stream, mut peer) = UnixStream::pair().unwrap();
        wire::write(&mut peer, &json!({"version":2,"pid":1})).unwrap();
        let mut agent = Agent::attach(stream, 1, Features::default()).unwrap();
        wire::write(&mut peer, &json!({"sequence":sequence, "error":code})).unwrap();
        let call = agent.call(
            cmd,
            &json!({"key":key,"revision":1}),
            "test",
            host::continuous() + 1000,
        );
        assert_eq!(call, Err(expected));
        assert_eq!(agent.synchronized(), sequence == 1);
    }
}

#[test]
fn pointer_frames_require_tickets_and_begin_only_tap_counts() {
    let mut request: Request = serde_json::from_value(json!({
        "v":2,"id":"test","cmd":"pointer","auth":appsim::credential(),
        "instance":"1".repeat(32),"generation":"2".repeat(32),
        "args":{"pointer_id":"a".repeat(32),"phase":"begin","revision":3,"x":2.5,"y":1}
    }))
    .unwrap();
    assert_eq!(required_access("pointer"), "drive");
    assert_eq!(request.validate(true), Err(Error("invalid_request")));
    request.ticket = "3".repeat(32);
    assert_eq!(request.validate(true), Ok(()));
    assert_eq!(validate(&request), Err(Error("invalid_request")));
    for value in [json!(null), json!(true), json!(0), json!(3), json!(1.0)] {
        request.args["tap_count"] = value;
        assert_eq!(validate(&request), Err(Error("invalid_request")));
    }
    for count in [1, 2] {
        request.args["tap_count"] = count.into();
        assert_eq!(validate(&request), Ok(()));
    }
    for (key, bad) in [
        ("pointer_id", json!("A".repeat(32))),
        ("pointer_id", json!("a".repeat(33))),
        ("phase", json!("press")),
        ("x", json!("1")),
        ("y", json!(null)),
        ("revision", json!(-1)),
        ("extra", json!(true)),
    ] {
        let mut invalid = request.clone();
        invalid.args[key] = bad;
        assert_eq!(validate(&invalid), Err(Error("invalid_request")));
    }
    for phase in ["move", "end", "cancel"] {
        request.args["phase"] = phase.into();
        request.args["tap_count"] = Value::Null;
        assert_eq!(validate(&request), Err(Error("invalid_request")));
        request.args.as_object_mut().unwrap().remove("tap_count");
        assert_eq!(validate(&request), Ok(()));
    }
    request.cmd = "pointer_cancel".into();
    assert!(!wire::changes_ui(&request.cmd));
    assert_eq!(validate(&request), Err(Error("unknown_command")));
}

#[test]
fn fill_requires_drive_and_projects_only_the_receipt() {
    assert_eq!(required_access("fill"), "drive");
    let (stream, mut peer) = UnixStream::pair().unwrap();
    wire::write(&mut peer, &json!({"version":2,"pid":1})).unwrap();
    let mut agent = Agent::attach(stream, 1, Features::default()).unwrap();
    let args = json!({"text":"fixture-canary","revision":1});
    wire::write(
        &mut peer,
        &json!({
            "dispatched":true,"sequence":1,"text":args["text"],"extra":args
        }),
    )
    .unwrap();
    let receipt = agent
        .call("fill", &args, "generation", host::continuous() + 1000)
        .unwrap();
    assert_eq!(receipt, json!({"dispatched":true,"sequence":1}));
    peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let command: Value = wire::read(&mut BufReader::new(peer), wire::REQUEST_LIMIT).unwrap();
    assert_eq!(command["readOnly"], false);
    assert_eq!(command["cmd"], "fill");
}

#[test]
fn hit_observations_share_tree_revisions_and_redaction() {
    assert_eq!(required_access("hit_test"), "read");
    let (stream, mut peer) = UnixStream::pair().unwrap();
    wire::write(&mut peer, &json!({"version":2,"pid":1})).unwrap();
    let mut agent = Agent::attach(stream, 1, Features::default()).unwrap();
    let mut revision = Value::Null;
    for (sequence, cmd, args, hit) in [
        (1, "tree", json!({}), None),
        (
            2,
            "hit_test",
            json!({"x":2,"y":3,"revision":9}),
            Some(json!({"kind":"exact","index":0})),
        ),
        (
            3,
            "hit_test",
            json!({"x":40,"y":60,"revision":9}),
            Some(json!({"kind":"none"})),
        ),
        (4, "tree", json!({"containers":true}), None),
        (5, "tree", json!({}), None),
    ] {
        let mut reply = json!({"sequence":sequence,"partial":false,
            "geometry":{"width":390,"height":844,"revision":9},
            "nodes":[{"role":"textField","frame":[0,0,12,18],"secure":true,"value":"filtered"}]});
        if sequence == 5 {
            // A moving viewport can contain no exposed controls.
            reply["scrolling"] = true.into();
        }
        if let Some(hit) = hit {
            reply["hit"] = hit;
        }
        wire::write(&mut peer, &reply).unwrap();
        let result = agent
            .call(cmd, &args, "generation", host::continuous() + 1000)
            .unwrap();
        assert!(result["nodes"][0].get("value").is_none());
        match sequence {
            1 => revision = result["revision"].clone(),
            2 | 3 => assert_eq!(result["revision"], revision),
            _ => assert_ne!(result["revision"], revision),
        }
    }
}

#[test]
fn announcements_require_an_exact_handshake_and_a_driver() {
    let attach = |reported: Option<Value>, requested| {
        let (stream, mut peer) = UnixStream::pair().unwrap();
        let mut hello = json!({"version":2,"pid":1});
        if let Some(flag) = reported {
            hello["capture_announcements"] = flag;
        }
        wire::write(&mut peer, &hello).unwrap();
        let features = Features {
            capture_announcements: requested,
            ..Features::default()
        };
        (Agent::attach(stream, 1, features), peer)
    };
    assert_eq!(required_access("announcements"), "drive");
    let mut req: Request = serde_json::from_value(json!({
        "v":2,"id":"test","cmd":"announcements","auth":appsim::credential(),
        "instance":"1".repeat(32),"generation":"2".repeat(32)
    }))
    .unwrap();
    assert_eq!(req.validate(true).and_then(|_| validate(&req)), Ok(()));
    req.ticket = "3".repeat(32);
    assert_eq!(req.validate(true), Err(Error("invalid_request")));
    for (reported, requested) in [
        (None, true),
        (Some(json!(true)), false),
        (Some(json!(false)), false),
        (Some(Value::Null), false),
        (Some(json!(1)), true),
    ] {
        assert!(matches!(
            attach(reported, requested).0,
            Err(Error("agent_handshake_failed"))
        ));
    }
    let read = |agent: &mut Agent, args: Value| {
        agent.call("announcements", &args, "test", host::continuous() + 1000)
    };
    assert_eq!(
        read(&mut attach(None, false).0.unwrap(), json!({})),
        Err(Error("unsupported"))
    );
    let (agent, mut peer) = attach(Some(json!(true)), true);
    let mut agent = agent.unwrap();
    assert_eq!(
        read(&mut agent, json!({"limit":17})),
        Err(Error("invalid_request"))
    );
    let expected = json!({"sequence":1,"partial":true,"oldest":1,"next":1,
        "more":false,"overwritten":0,"expired":0,
        "entries":[{"id":1,"elapsed_ms":5,"text":"Ready","truncated":false}]});
    let mut report = expected.clone();
    report["raw"] = "untrusted".into();
    report["entries"][0]["extra"] = "untrusted".into();
    wire::write(&mut peer, &report).unwrap();
    assert_eq!(read(&mut agent, json!({})).unwrap(), expected);
    peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let request: Value = wire::read(&mut BufReader::new(&mut peer), wire::REQUEST_LIMIT).unwrap();
    assert_eq!(request["cmd"], "announcements");
    assert_eq!(request["readOnly"], true);
    assert_eq!(request["after"], 0);
    assert_eq!(request["limit"], 16);
    assert!(request.get("ticket").is_none());
    wire::write(&mut peer, &json!({"sequence":2,"error":"untrusted"})).unwrap();
    assert_eq!(read(&mut agent, json!({})), Err(INVALID));
    report["sequence"] = 3.into();
    report["entries"][0]["text"] = Value::Null;
    wire::write(&mut peer, &report).unwrap();
    assert_eq!(read(&mut agent, json!({})), Err(INVALID));
}

#[test]
fn console_requires_a_confirmed_mode_and_never_forwards_native_text() {
    let attach = |reported: Option<Value>, requested| {
        let (stream, mut peer) = UnixStream::pair().unwrap();
        let mut hello = json!({"version":2,"pid":1});
        if let Some(level) = reported {
            hello["console_level"] = level;
        }
        wire::write(&mut peer, &hello).unwrap();
        let features = Features {
            console_level: requested,
            ..Features::default()
        };
        (Agent::attach(stream, 1, features), peer)
    };
    let info = Some(appsim::ConsoleLevel::Info);
    assert_eq!(required_access("console"), "drive");
    for (reported, requested) in [
        (None, info),
        (Some(json!("info")), None),
        (Some(json!("fault")), info),
        (Some(Value::Null), None),
        (Some(json!("extra")), None),
    ] {
        assert!(matches!(
            attach(reported, requested).0,
            Err(Error("agent_handshake_failed"))
        ));
    }
    let read =
        |agent: &mut Agent| agent.call("console", &json!({}), "test", host::continuous() + 1000);
    assert_eq!(
        read(&mut attach(None, None).0.unwrap()),
        Err(Error("unsupported"))
    );
    let (agent, mut peer) = attach(Some(json!("info")), info);
    let mut agent = agent.unwrap();
    let expected = json!({"sequence":1,"level":"info","partial":true,"oldest":0,
        "next":0,"more":false,"overwritten":0,"expired":0,"entries":[]});
    let mut report = expected.clone();
    report["message"] = "untrusted".into();
    wire::write(&mut peer, &report).unwrap();
    assert_eq!(read(&mut agent).unwrap(), expected);
    peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let request: Value = wire::read(&mut BufReader::new(peer), wire::REQUEST_LIMIT).unwrap();
    assert_eq!(request["readOnly"], true);
    assert_eq!(request["after"], 0);
    assert_eq!(request["limit"], 64);
}

#[test]
fn camera_commands_separate_observation_from_bounded_mutation() {
    let request = |cmd: &str, args: Value| {
        let req: Request = serde_json::from_value(json!({
            "v":2, "id":"test", "cmd":cmd, "args":args, "auth":appsim::credential(),
            "instance":"1".repeat(32), "generation":"2".repeat(32),
            "ticket":if cmd == "camera_source" { "3".repeat(32) } else { String::new() }
        }))
        .unwrap();
        req.validate(true)?;
        validate(&req)
    };
    assert_eq!(required_access("camera"), "read");
    assert_eq!(required_access("camera_source"), "drive");
    assert_eq!(request("camera", json!({})), Ok(()));
    assert_eq!(
        request("camera", json!({"source":1})),
        Err(Error("invalid_request"))
    );
    assert_eq!(request("camera_source", json!({"source":1})), Ok(()));
    assert_eq!(
        request("camera_source", json!({"source":2,"qr":"é".repeat(128)})),
        Ok(())
    );
    for invalid in [
        json!({}),
        json!({"source":true}),
        json!({"source":1.0}),
        json!({"source":3}),
        json!({"source":2,"qr":null}),
        json!({"source":1,"qr":1}),
        json!({"source":2,"qr":""}),
        json!({"source":1,"qr":"bad\0text"}),
        json!({"source":1,"qr":"é".repeat(129)}),
        json!({"source":1,"extra":true}),
    ] {
        assert_eq!(
            request("camera_source", invalid),
            Err(Error("invalid_request"))
        );
    }
}

#[test]
fn microphone_is_a_ticketless_read_bound_to_the_installed_fixture() {
    let mut req: Request = serde_json::from_value(json!({
        "v":2, "id":"test", "cmd":"microphone", "auth":appsim::credential(),
        "instance":"1".repeat(32), "generation":"2".repeat(32)
    }))
    .unwrap();
    assert!(wire::LIVE_READS.contains(&"microphone"));
    assert_eq!(required_access("microphone"), "read");
    assert_eq!(req.validate(true).and_then(|_| validate(&req)), Ok(()));
    req.ticket = "3".repeat(32);
    assert_eq!(req.validate(true), Err(Error("invalid_request")));
    req.ticket.clear();
    req.args = json!({"recording":true});
    assert_eq!(validate(&req), Err(Error("invalid_request")));

    let attach = |reported: Option<Value>, requested| {
        let (stream, mut peer) = UnixStream::pair().unwrap();
        let mut hello = json!({"version":2,"pid":1,"synthetic_camera":true});
        if let Some(value) = reported {
            hello["synthetic_microphone"] = value;
        }
        wire::write(&mut peer, &hello).unwrap();
        let features = Features {
            synthetic_camera: true,
            synthetic_microphone: requested,
            ..Features::default()
        };
        (Agent::attach(stream, 1, features), peer)
    };
    for (reported, requested) in [
        (None, true),
        (Some(json!(false)), true),
        (Some(json!(true)), false),
        (Some(json!(1)), true),
        (Some(Value::Null), false),
    ] {
        assert!(matches!(
            attach(reported, requested).0,
            Err(Error("agent_handshake_failed"))
        ));
    }
    let read =
        |agent: &mut Agent| agent.call("microphone", &json!({}), "test", host::continuous() + 1000);
    for inactive in [None, Some(json!(false))] {
        let (agent, _peer) = attach(inactive, false);
        assert_eq!(read(&mut agent.unwrap()), Err(Error("unsupported")));
    }
    let (agent, mut peer) = attach(Some(json!(true)), true);
    let mut agent = agent.unwrap();
    wire::write(
        &mut peer,
        &json!({
            "sequence":1,"recording":true,"completed":2,"source":"tone","repeat":false,"path":"private","audio":[1,2,3]
        }),
    )
    .unwrap();
    assert_eq!(
        read(&mut agent),
        Ok(json!({"recording":true,"completed":2,"source":"tone","repeat":false,"sequence":1}))
    );
    peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let command: Value = wire::read(&mut BufReader::new(&mut peer), wire::REQUEST_LIMIT).unwrap();
    assert_eq!(command["cmd"], "microphone");
    assert_eq!(command["readOnly"], true);
    assert!(command.get("ticket").is_none());
    wire::write(
        &mut peer,
        &json!({"sequence":2,"recording":false,"completed":-1}),
    )
    .unwrap();
    assert_eq!(read(&mut agent), Err(INVALID));
    assert!(!agent.synchronized());
}

/// Opt-ins must agree with the features installed in this exact process.
#[derive(Default, PartialEq)]
pub struct Features {
    pub tools: appsim::ToolOptions,
    pub synthetic_camera: bool,
    pub synthetic_microphone: bool,
    pub console_level: Option<appsim::ConsoleLevel>,
    pub capture_announcements: bool,
}

pub struct Agent {
    channel: BufReader<Timed<UnixStream>>,
    sequence: u64,
    synchronized: bool,
    features: Features,
}

enum Capture {
    Console(appsim::ConsoleLevel),
    Announcements,
}

impl Agent {
    pub fn attach(stream: UnixStream, pid: i32, features: Features) -> Result<Self> {
        let mut stream = Timed::private(stream)?;
        stream.until(Some(Instant::now() + Duration::from_secs(120)));
        let mut channel = BufReader::new(stream);
        let hello: Value = wire::read(&mut channel, 1024)?;
        let synthetic_input = |name: &str| match hello.get(name) {
            None => Ok(false),
            Some(flag) => flag.as_bool().ok_or(Error("agent_handshake_failed")),
        };
        // Compare the exact positive option set. Missing modules, unknown
        // fields and false-valued extras cannot acknowledge an installation.
        if hello.get("tools")
            != (!features.tools.is_empty())
                .then(|| json!(features.tools))
                .as_ref()
        {
            return Err(Error("agent_handshake_failed"));
        }
        let installed = Features {
            tools: features.tools,
            synthetic_camera: synthetic_input("synthetic_camera")?,
            synthetic_microphone: synthetic_input("synthetic_microphone")?,
            console_level: appsim::ConsoleLevel::requested(&hello)
                .map_err(|_| Error("agent_handshake_failed"))?,
            capture_announcements: match hello.get("capture_announcements") {
                None => false,
                Some(Value::Bool(true)) => true,
                _ => return Err(Error("agent_handshake_failed")),
            },
        };
        if hello["version"] != 2 || hello["pid"] != pid || installed != features {
            return Err(Error("agent_handshake_failed"));
        }
        Ok(Self {
            channel,
            sequence: 0,
            synchronized: true,
            features,
        })
    }

    pub fn synchronized(&self) -> bool {
        self.synchronized
    }

    pub fn call(
        &mut self,
        cmd: &str,
        args: &Value,
        generation: &str,
        deadline: u64,
    ) -> Result<Value> {
        let now = host::continuous();
        if !self.synchronized {
            return Err(Error("disconnected"));
        }
        if now >= deadline {
            return Err(Error("deadline"));
        }
        if !self.features.tools.allows(cmd) {
            return Err(Error("unsupported"));
        }
        let capture = match cmd {
            "microphone" | "microphone_source" if !self.features.synthetic_microphone => {
                return Err(Error("unsupported"));
            }
            "console" => {
                let level = self.features.console_level.ok_or(Error("unsupported"))?;
                Some((Capture::Console(level), wire::console_query(args)?))
            }
            "announcements" if self.features.capture_announcements => {
                Some((Capture::Announcements, wire::announcement_query(args)?))
            }
            "announcements" => return Err(Error("unsupported")),
            _ => None,
        };
        let mut command = match &capture {
            Some((_, (after, limit))) => json!({"after":after,"limit":limit}),
            None => args.clone(),
        };
        let media = if matches!(cmd, "camera_source" | "microphone_source")
            && command.get("path").is_some()
        {
            let bytes = media_file(
                command["path"].as_str().ok_or(Error("invalid_request"))?,
                cmd == "camera_source",
            )?;
            command.as_object_mut().unwrap().remove("path");
            command["media_bytes"] = bytes.len().into();
            Some(bytes)
        } else {
            None
        };
        let since = command
            .as_object_mut()
            .ok_or(Error("invalid_request"))?
            .remove("since");
        self.sequence += 1;
        command["sequence"] = self.sequence.into();
        command["cmd"] = cmd.into();
        command["deadline"] = deadline.into();
        // Only reads can wait for an earlier UI dispatch to drain. Never
        // derive this bit from the public request's arguments.
        command["readOnly"] = wire::LIVE_READS.contains(&cmd).into();
        // The main-thread budget and the transport deadline serve different
        // purposes. Drain a delayed probe response before issuing another
        // sequence. A partial frame poisons this channel permanently.
        let allowance = if cmd == "geometry" {
            (deadline - now + 250).max(5000)
        } else {
            deadline - now + 250
        };
        self.channel
            .get_mut()
            .until(Some(Instant::now() + Duration::from_millis(allowance)));
        self.synchronized = false;
        wire::write(self.channel.get_mut(), &command)?;
        if let Some(bytes) = media {
            self.channel.get_mut().write_all(&bytes)?;
        }
        let mut result: Value = wire::read(&mut self.channel, wire::JSON_LIMIT).map_err(|e| {
            if e.0 == "deadline" {
                Error("agent_timeout")
            } else {
                e
            }
        })?;
        if result["sequence"] != self.sequence {
            return Err(Error("agent_sequence_mismatch"));
        }
        if let Some(code) = result.get("error") {
            self.synchronized = true;
            return Err(match code.as_str() {
                Some("no_surface") => Error("no_surface"),
                Some("no_focus") => Error("no_focus"),
                Some("invalid_request") => Error("invalid_request"),
                Some("conflict") => Error("conflict"),
                Some("ui_stalled") => Error("ui_stalled"),
                Some("stale_geometry") => Error("stale_geometry"),
                Some("stale_target") => Error("stale_target"),
                Some("outside_surface") => Error("outside_surface"),
                Some("deadline") => Error("deadline"),
                Some("capture_failed") => Error("capture_failed"),
                Some("storage_failed") => Error("storage_failed"),
                Some("clipboard_oversize")
                    if cmd == "key"
                        && matches!(args["key"].as_str(), Some("copy" | "cut" | "paste")) =>
                {
                    Error("clipboard_oversize")
                }
                Some("oversize") => Error("oversize"),
                Some("unsupported") => Error("unsupported"),
                Some("input_failed" | "agent_exception") => Error("agent_exception"),
                _ => INVALID,
            });
        }
        if wire::changes_ui(cmd) || cmd == "pointer_cancel" {
            if result["dispatched"] != true {
                return Err(INVALID);
            }
            self.synchronized = true;
            // Only the two lifecycle values can accompany Home input.
            let mut receipt = json!({"dispatched":true,"sequence":self.sequence});
            if matches!(cmd, "touch" | "double_tap" | "pointer")
                && let Some(state) = result.get("app_state")
            {
                if !matches!(state.as_str(), Some("foreground" | "background")) {
                    return Err(INVALID);
                }
                receipt["app_state"] = state.clone();
            }
            return Ok(receipt);
        }
        if let Some(tool) = appsim::tools::command(cmd) {
            (tool.check)(cmd, args, &result).map_err(|_| INVALID)?;
            self.synchronized = true;
            return Ok(result);
        }
        if cmd == "notification_status" {
            let status = appsim::NotificationStatus::from_reply(result).map_err(|_| INVALID)?;
            self.synchronized = true;
            return Ok(json!(status));
        }
        if matches!(cmd, "stream_rate" | "app_rate") {
            if result["fps"] != args["fps"] {
                return Err(INVALID);
            }
            self.synchronized = true;
            return Ok(json!({"fps":args["fps"]}));
        }
        if cmd == "stream_status" {
            let status = appsim::StreamStatus::from_reply(result).map_err(|_| INVALID)?;
            self.synchronized = true;
            return Ok(json!(status));
        }
        if cmd == "microphone" {
            // Only counters and recording state can leave the agent. Never
            // relay arbitrary fields, including paths or encoded audio.
            let state = appsim::Microphone {
                source: serde_json::from_value(result["source"].clone()).map_err(|_| INVALID)?,
                repeat: result["repeat"].as_bool().ok_or(INVALID)?,
                recording: result["recording"].as_bool().ok_or(INVALID)?,
                completed: result["completed"].as_u64().ok_or(INVALID)?,
                sequence: self.sequence,
            };
            self.synchronized = true;
            return Ok(json!(state));
        }
        if cmd == "camera" {
            // Do not pass through arbitrary native fields, nested geometry,
            // captured content or QR data in this state-only report.
            let state = appsim::Camera::from_reply(result, self.features.synthetic_camera)
                .map_err(|_| INVALID)?;
            let mut report = json!(state);
            report["sequence"] = self.sequence.into();
            self.synchronized = true;
            return Ok(report);
        }
        if let Some((capture, (after, limit))) = capture {
            // Project the page and each entry. No arbitrary native fields
            // can reach callers or become part of a diagnostic.
            let page = match capture {
                Capture::Console(level) => json!(
                    appsim::ConsolePage::from_reply(result, level, after, limit)
                        .map_err(|_| INVALID)?
                ),
                Capture::Announcements => json!(
                    appsim::AnnouncementPage::from_reply(result, after, limit)
                        .map_err(|_| INVALID)?
                ),
            };
            self.synchronized = true;
            return Ok(page);
        }
        let geometry = &result["geometry"];
        for key in ["width", "height"] {
            if !geometry[key]
                .as_f64()
                .is_some_and(|n| n > 0.0 && n <= 65536.0)
            {
                return Err(INVALID);
            }
        }
        if let Some(time) = geometry["visual"].get("statusBarTime")
            && (cmd != "geometry"
                || !self.features.tools.simulated_clock
                || geometry["visual"]["statusBarVisible"] != true
                || !time.as_str().is_some_and(wire::valid_status_time))
        {
            return Err(INVALID);
        }
        if geometry["revision"].as_u64().is_none() {
            return Err(INVALID);
        }
        if cmd == "permissions" && !result["locationServicesEnabled"].is_boolean() {
            return Err(INVALID);
        }
        if cmd == "look" {
            appsim::DisplaySettings::validate_look(&result, true).map_err(|_| INVALID)?;
            appsim::AccessibilitySettings::validate_look(&result, true).map_err(|_| INVALID)?;
        }
        if matches!(cmd, "tree" | "hit_test") {
            if !wire::sanitize_tree(&mut result, args["containers"] == true) {
                return Err(INVALID);
            }
            // The query point and its classification are not part of the
            // snapshot. A later conditional tree read uses the same hash.
            let revision = format!(
                "{:x}",
                Sha256::digest(serde_json::to_vec(&(
                    generation,
                    args["containers"] == true,
                    &result["geometry"],
                    &result["nodes"],
                    &result["partial"],
                    result["scrolling"] == true,
                    result["transitioning"] == true,
                ))?)
            );
            if result["partial"] == false && since.as_ref().is_some_and(|value| value == &revision)
            {
                self.synchronized = true;
                return Ok(json!({"revision":revision,"sequence":self.sequence,"unchanged":true}));
            }
            result["revision"] = revision.into();
            if cmd == "hit_test" {
                let query = wire::HitQuery::parse(args)?;
                appsim::Hit::validate(&mut result, &query).map_err(|_| INVALID)?;
            }
        }
        if cmd == "shot" {
            let size = result["length"]
                .as_u64()
                .filter(|n| (8..=wire::IMAGE_LIMIT as u64).contains(n))
                .ok_or(INVALID)?;
            let mut image = vec![0; size as usize];
            self.channel.read_exact(&mut image)?;
            if !image.starts_with(b"\x89PNG\r\n\x1a\n") {
                return Err(INVALID);
            }
            result["sha256"] = format!("{:x}", Sha256::digest(&image)).into();
            result["data"] = STANDARD.encode(image).into();
        }
        self.synchronized = true;
        Ok(result)
    }
}

pub fn send_viewer(channel: &UnixStream, viewer: &UnixStream, fps: u8, scale: u8) -> Result<()> {
    let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
    let fds = [viewer.as_fd()];
    let mut ancillary = SendAncillaryBuffer::new(&mut space);
    if !ancillary.push(SendAncillaryMessage::ScmRights(&fds)) {
        return Err(Error("stream_failed"));
    }
    // A single byte and the descriptor travel together even on a stream
    // socket. Rates fit in six bits, with the upper two reserved for scale.
    let options = fps | ((scale - 1) << 6);
    sendmsg(
        channel,
        &[IoSlice::new(&[options])],
        &mut ancillary,
        SendFlags::DONTWAIT,
    )
    .map_err(|_| Error("stream_failed"))?;
    Ok(())
}

#[test]
fn optional_tools_require_exact_installation_and_driver_access() {
    let tools = appsim::ToolOptions {
        synthetic_biometrics: true,
        capture_audio: true,
        diagnostics: true,
        ..Default::default()
    };
    for (reported, expected) in [
        (None, false),
        (Some(json!(tools)), true),
        (
            Some(json!({"synthetic_biometrics":true,"capture_audio":true})),
            false,
        ),
        (
            Some(json!({"capture_audio":1,"diagnostics":true,"synthetic_biometrics":true})),
            false,
        ),
        (
            Some(
                json!({"capture_audio":true,"diagnostics":true,"synthetic_biometrics":true,"extra":false}),
            ),
            false,
        ),
    ] {
        let (stream, mut peer) = UnixStream::pair().unwrap();
        let mut hello = json!({"version":2,"pid":1});
        if let Some(flags) = reported {
            hello["tools"] = flags;
        }
        wire::write(&mut peer, &hello).unwrap();
        let attached = Agent::attach(
            stream,
            1,
            Features {
                tools,
                ..Default::default()
            },
        );
        assert_eq!(attached.is_ok(), expected);
    }
    for cmd in wire::LIVE_READS.iter().chain(wire::LIVE_MUTATIONS) {
        if appsim::tools::command(cmd).is_some() {
            assert_eq!(required_access(cmd), "drive");
        }
    }
    assert_eq!(required_access("geometry"), "read");
}
