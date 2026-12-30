//! Offline, per-generation Foundation time and time zone simulation.
use crate::{Control, Dispatch, Result, Submission, decode, tools, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The final millisecond of 2199 UTC. Input anchors must also be nonnegative.
pub const MAX_UNIX_MS: u64 = 7_258_118_399_999;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClockMode {
    Real,
    Fixed,
    Running,
}

/// A running anchor advances at normal speed from the instant of dispatch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum ClockSetting {
    Real,
    Fixed { unix_ms: u64 },
    Running { unix_ms: u64 },
}

/// `time_zone` is the requested identifier, or `system` for the inherited zone.
/// The offset is evaluated at the reported instant, including daylight saving.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RegionalClock {
    pub mode: ClockMode,
    pub unix_ms: u64,
    pub time_zone: String,
    pub offset_seconds: i32,
    pub sequence: u64,
}

// Keep the grammar in sync with native/regional_clock.m. Only the app process
// can resolve identifiers against its own installed time zone database.
fn valid_zone(zone: &str) -> bool {
    zone.len() <= 64
        && (matches!(zone, "system" | "UTC" | "GMT") || zone.contains('/'))
        && zone.split('/').all(|part| {
            part.as_bytes().first().is_some_and(u8::is_ascii_alphabetic)
                && part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'+'))
        })
}

#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    if cmd == "regional_clock" && fields.is_empty() {
        return Ok(());
    }
    if cmd != "set_regional_clock"
        || fields.is_empty()
        || fields
            .keys()
            .any(|key| !matches!(key.as_str(), "mode" | "unix_ms" | "time_zone"))
        || fields
            .get("time_zone")
            .is_some_and(|zone| !zone.as_str().is_some_and(valid_zone))
    {
        return Err(invalid);
    }
    match fields.get("mode").map(Value::as_str) {
        None | Some(Some("real")) if !fields.contains_key("unix_ms") => Ok(()),
        Some(Some("fixed" | "running"))
            if args["unix_ms"].as_u64().is_some_and(|ms| ms <= MAX_UNIX_MS) =>
        {
            Ok(())
        }
        _ => Err(invalid),
    }
}

#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_response");
    if reply["sequence"].as_u64().is_none_or(|seq| seq == 0) {
        return Err(invalid);
    }
    match cmd {
        "regional_clock" if reply["mode"].is_string() => {
            let state = RegionalClock::deserialize(reply).map_err(|_| invalid)?;
            if !valid_zone(&state.time_zone)
                || !(-86_400..=86_400).contains(&state.offset_seconds)
                || state.unix_ms > MAX_UNIX_MS
            {
                return Err(invalid);
            }
        }
        "set_regional_clock"
            if reply["dispatched"] == true
                && reply.as_object().is_some_and(|fields| fields.len() == 2) => {}
        _ => return Err(invalid),
    }
    Ok(())
}

/// Check whether the negotiated tool set includes the offline clock.
pub fn negotiated(hello: &Value) -> Result<bool> {
    tools::validate_hello(hello).map(|options| options.simulated_clock)
}

impl Control {
    /// Read the instance clock with drive access and no ticket.
    pub fn regional_clock(&mut self) -> Result<RegionalClock> {
        decode(self.call("regional_clock", "", json!({}))?)
    }

    /// Change time and/or zone. An omitted property retains its current state.
    /// Use `Some(ClockSetting::Real), Some("system")` to reset both.
    pub fn set_regional_clock(
        &mut self,
        ticket: &str,
        clock: Option<ClockSetting>,
        time_zone: Option<&str>,
    ) -> Result<Submission<Dispatch>> {
        let mut args = clock.map_or_else(|| json!({}), |setting| json!(setting));
        if let Some(zone) = time_zone {
            args["time_zone"] = zone.into();
        }
        self.dispatch("set_regional_clock", ticket, args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::malformed;

    #[test]
    fn partial_updates_are_bounded_and_explicit() {
        let valid = |args| validate("set_regional_clock", &args);
        assert_eq!(validate("regional_clock", &json!({})), Ok(()));
        assert!(validate("regional_clock", &json!({"mode":"real"})).is_err());
        assert!(validate("other", &json!({})).is_err());
        for input in [
            json!(ClockSetting::Real),
            json!(ClockSetting::Fixed { unix_ms: 0 }),
            json!(ClockSetting::Running {
                unix_ms: MAX_UNIX_MS
            }),
            json!({"mode":"fixed","unix_ms":999,"time_zone":"Etc/GMT+5"}),
            json!({"time_zone":"America/Argentina/Buenos_Aires"}),
            json!({"mode":"real","time_zone":"system"}),
            json!({"time_zone":"UTC"}),
        ] {
            assert_eq!(valid(input), Ok(()));
        }
        for input in [
            Value::Null,
            json!([]),
            json!({}),
            json!({"mode":null}),
            json!({"mode":"guess"}),
            json!({"time_zone":false}),
            json!({"mode":"real","unix_ms":0}),
            json!({"mode":"fixed"}),
            json!({"mode":"running","unix_ms":-1}),
            json!({"mode":"fixed","unix_ms":MAX_UNIX_MS+1}),
            json!({"mode":"fixed","unix_ms":true}),
            json!({"mode":"fixed","unix_ms":1.0}),
            json!({"mode":"fixed","unix_ms":"0"}),
            json!({"time_zone":"GMT","unix_ms":50}),
            json!({"time_zone":"GMT","since":1}),
        ] {
            assert_eq!(valid(input), Err(wire::Error("invalid_request")));
        }
        for zone in [
            "",
            "PST",
            "../UTC",
            "/UTC",
            "Etc/",
            "Etc//UTC",
            "Etc/./GMT",
            "Etc/0",
            "Etc/Ｘ",
            "UTC\n",
            "Etc/U\0TC",
            ":America/Denver",
            &format!("Etc/{}", "Z".repeat(61)),
        ] {
            assert_eq!(
                valid(json!({"time_zone":zone})),
                Err(wire::Error("invalid_request"))
            );
        }
    }

    #[test]
    fn clock_replies_reject_unbounded_data_and_unknown_fields() {
        let reply = json!({"mode":"fixed","time_zone":"America/New_York",
                           "unix_ms":0,"offset_seconds":-18000,"sequence":1});
        assert_eq!(checked("regional_clock", &reply), Ok(()));
        for key in reply.as_object().unwrap().keys() {
            let mut bad = reply.clone();
            bad.as_object_mut().unwrap().remove(key);
            assert!(checked("regional_clock", &bad).is_err());
        }
        for (key, value) in [
            ("mode", json!("local")),
            ("mode", json!({"fixed":null})),
            ("unix_ms", json!(MAX_UNIX_MS + 1)),
            ("offset_seconds", json!(86401)),
            ("offset_seconds", json!(-86401)),
            ("time_zone", json!("A/..")),
            ("time_zone", json!(false)),
            ("sequence", json!(0)),
            ("other", json!({"unexpected":true})),
        ] {
            let mut bad = reply.clone();
            bad[key] = value;
            assert!(checked("regional_clock", &bad).is_err());
        }
        let receipt = json!({"dispatched":true, "sequence":2});
        assert!(checked("other", &receipt).is_err());
        assert_eq!(checked("set_regional_clock", &receipt), Ok(()));
        for bad in [
            json!({"dispatched":false,"sequence":1}),
            json!({"dispatched":true,"sequence":0}),
            json!({"dispatched":true,"sequence":1,"time_zone":"GMT"}),
        ] {
            assert!(checked("set_regional_clock", &bad).is_err());
        }
    }

    #[test]
    fn feature_requires_an_offline_clock_and_both_commands() {
        assert_eq!(negotiated(&json!({"commands":[],"fidelity":{}})), Ok(false));
        let enabled = json!({"simulated_clock":true, "offline":true,
            "commands":["regional_clock","set_regional_clock"],
            "fidelity":{"regional_clock":"foundation"}});
        assert_eq!(negotiated(&enabled), Ok(true));
        for (key, value) in [
            ("simulated_clock", json!(false)),
            ("simulated_clock", json!(1)),
            ("offline", json!(false)),
            ("fidelity", json!({"regional_clock":"native"})),
            ("commands", json!(["regional_clock"])),
            (
                "commands",
                json!(["regional_clock", "set_regional_clock", "regional_clock"]),
            ),
        ] {
            let mut malformed_hello = enabled.clone();
            malformed_hello[key] = value;
            assert_eq!(negotiated(&malformed_hello), Err(malformed()));
        }
    }
}
