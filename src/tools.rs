//! Generation-local tools. An omitted option never inherits an earlier opt-in.
use crate::{ClientError, Control, Result, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ToolOptions {
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub synthetic_biometrics: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub simulated_clock: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub synthetic_motion: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub synthetic_bluetooth: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub synthetic_notifications: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub sample_libraries: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub diagnostics: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub capture_network: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub capture_audio: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub metro_port: Option<u16>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub loopback_proxy: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub inspect_data: bool,
}

impl ToolOptions {
    pub const KEYS: &'static [&'static str] = &[
        "synthetic_biometrics",
        "simulated_clock",
        "synthetic_motion",
        "synthetic_bluetooth",
        "synthetic_notifications",
        "sample_libraries",
        "diagnostics",
        "capture_network",
        "capture_audio",
        "metro_port",
        "loopback_proxy",
        "inspect_data",
    ];

    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    pub fn validate(self, offline: bool, loopback_port: Option<u16>) -> wire::Result<()> {
        if (loopback_port.is_some() && !offline)
            || (self.loopback_proxy && loopback_port.unwrap_or(0) == 0)
            || self
                .metro_port
                .is_some_and(|port| port == 0 || Some(port) != loopback_port || self.loopback_proxy)
        {
            return Err(wire::Error("invalid_request"));
        }
        Ok(())
    }

    /// Extract only tool fields from a wider launch, hello or status object.
    pub fn from_fields(fields: &Value) -> wire::Result<Self> {
        let invalid = wire::Error("invalid_request");
        if !fields.is_object() || fields.get("metro_port").is_some_and(Value::is_null) {
            return Err(invalid);
        }
        let options = Self::deserialize(fields).map_err(|_| invalid)?;
        let port = fields["loopback_port"]
            .as_u64()
            .and_then(|p| p.try_into().ok());
        options.validate(fields["offline"] == true, port)?;
        Ok(options)
    }

    /// Owner-side data inspection never needs an in-process adapter.
    pub fn native(self) -> Self {
        Self {
            inspect_data: false,
            ..self
        }
    }

    pub fn advertise(self, object: &mut Value) {
        if let Value::Object(fields) = json!(self) {
            object
                .as_object_mut()
                .expect("protocol object")
                .extend(fields);
        }
    }

    pub fn fidelity(self, object: &mut Value) {
        if self.capture_network {
            object["network_capture"] = json!({
                "api":"url_session_data_task", "body_limit":65536, "header_limit":16384,
                "body_callbacks":"completion_handler",
                "excluded":["webkit","sockets","background_tasks","uploads","downloads"]
            });
        }
        for (key, level) in self.levels() {
            if let Some(level) = level {
                object[key] = level.into();
            }
        }
    }

    fn levels(self) -> [(&'static str, Option<&'static str>); 12] {
        [
            (
                "biometrics",
                self.synthetic_biometrics.then_some("simulated"),
            ),
            (
                "regional_clock",
                self.simulated_clock.then_some("foundation"),
            ),
            ("motion", self.synthetic_motion.then_some("simulated")),
            ("bluetooth", self.synthetic_bluetooth.then_some("simulated")),
            (
                "user_notifications",
                self.synthetic_notifications.then_some("simulated"),
            ),
            (
                "sample_libraries",
                self.sample_libraries.then_some("partial"),
            ),
            ("diagnostics", self.diagnostics.then_some("process_sample")),
            ("network_flows", self.capture_network.then_some("partial")),
            ("audio_output", self.capture_audio.then_some("partial")),
            (
                "metro",
                self.metro_port
                    .is_some()
                    .then_some("react_native_dev_server"),
            ),
            (
                "loopback_proxy",
                self.loopback_proxy.then_some("fixture_http"),
            ),
            ("app_data", self.inspect_data.then_some("read_only")),
        ]
    }

    pub fn allows(self, cmd: &str) -> bool {
        command(cmd).is_none_or(|tool| (tool.enabled)(self))
    }
}

/// One command table for SDK and engine admission. A read is checked against
/// the originating arguments before any native fields cross either boundary.
#[doc(hidden)]
pub struct Command {
    enabled: fn(ToolOptions) -> bool,
    pub validate: fn(&str, &Value) -> wire::Result<()>,
    pub check: fn(&str, &Value, &Value) -> wire::Result<()>,
}

#[doc(hidden)]
pub fn command(cmd: &str) -> Option<Command> {
    Some(match cmd {
        "biometrics" | "biometric_enrollment" | "biometric_response" => Command {
            enabled: |o| o.synthetic_biometrics,
            validate: crate::biometrics::validate,
            check: |cmd, _, reply| crate::biometrics::checked(cmd, reply),
        },
        "regional_clock" | "set_regional_clock" => Command {
            enabled: |o| o.simulated_clock,
            validate: crate::regional_clock::validate,
            check: |cmd, _, reply| crate::regional_clock::checked(cmd, reply),
        },
        "motion" | "set_motion" | "shake" => Command {
            enabled: |o| o.synthetic_motion,
            validate: crate::motion::validate,
            check: |cmd, _, reply| crate::motion::checked(cmd, reply),
        },
        "bluetooth" | "set_bluetooth" => Command {
            enabled: |o| o.synthetic_bluetooth,
            validate: crate::bluetooth::validate,
            check: |cmd, _, reply| crate::bluetooth::checked(cmd, reply),
        },
        "user_notifications" | "deliver_notification" | "respond_notification" => Command {
            enabled: |o| o.synthetic_notifications,
            validate: crate::user_notifications::validate,
            check: |cmd, _, reply| crate::user_notifications::checked(cmd, reply),
        },
        "sample_libraries" => Command {
            enabled: |o| o.sample_libraries,
            validate: crate::sample_libraries::validate,
            check: |cmd, _, reply| crate::sample_libraries::checked(cmd, reply),
        },
        "diagnostics" | "diagnostic_logs" => Command {
            enabled: |o| o.diagnostics,
            validate: crate::diagnostics::validate,
            check: crate::diagnostics::checked_for,
        },
        "network_flows" | "network_flow" => Command {
            enabled: |o| o.capture_network,
            validate: crate::network_flows::validate,
            check: crate::network_flows::checked_for,
        },
        "audio_output" | "audio_samples" => Command {
            enabled: |o| o.capture_audio,
            validate: crate::audio_output::validate,
            check: crate::audio_output::checked_for,
        },
        "metro" | "metro_reload" => Command {
            enabled: |o| o.metro_port.is_some(),
            validate: crate::metro::validate,
            check: |cmd, _, reply| crate::metro::checked(cmd, reply),
        },
        _ => return None,
    })
}

// Older engines required offline isolation. Require an explicit
// advertisement before enabling the same adapters on connected runs.
pub(crate) fn simulation_supported(hello: &Value) -> bool {
    hello["offline"] == true
        || (hello["offline"] == false && hello["supports_connected_simulation"] == true)
}

pub(crate) fn validate_hello(hello: &Value) -> Result<ToolOptions> {
    let tools = ToolOptions::from_fields(hello).map_err(|_| malformed())?;
    if !tools.is_empty() && !simulation_supported(hello) {
        return Err(malformed());
    }
    match (tools.metro_port, hello.get("metro_app_id")) {
        (None, None) => {}
        (Some(_), Some(Value::String(id)))
            if !id.is_empty()
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-')) => {}
        _ => return Err(malformed()),
    }
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    for name in wire::LIVE_READS.iter().chain(wire::LIVE_MUTATIONS) {
        if command(name).is_some()
            && commands.iter().filter(|v| *v == name).count() != usize::from(tools.allows(name))
        {
            return Err(malformed());
        }
    }
    for (key, level) in tools.levels() {
        if hello["fidelity"].get(key) != level.map(Value::from).as_ref() {
            return Err(malformed());
        }
    }
    Ok(tools)
}

impl Control {
    pub(super) fn tool_call(
        &mut self,
        tool: Command,
        cmd: &str,
        ticket: &str,
        args: Value,
    ) -> Result<Value> {
        let write = wire::changes_ui(cmd);
        if (write && !wire::is_hex(ticket, 32)) || (!write && !ticket.is_empty()) {
            return Err(ClientError("invalid_request".into()));
        }
        (tool.validate)(cmd, &args)?;
        let tools = validate_hello(&self.hello)?;
        if !tools.allows(cmd) {
            return Err(ClientError("unsupported".into()));
        }
        if self.can_drive()? != Some(true) {
            return Err(ClientError("denied".into()));
        }
        let reply = self.exchange_live(cmd, ticket, args.clone())?;
        if !write {
            (tool.check)(cmd, &args, &reply).map_err(|_| malformed())?;
        }
        Ok(reply)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::LaunchOptions;
    use std::path::Path;

    fn full() -> ToolOptions {
        ToolOptions {
            synthetic_biometrics: true,
            simulated_clock: true,
            synthetic_motion: true,
            synthetic_bluetooth: true,
            synthetic_notifications: true,
            sample_libraries: true,
            diagnostics: true,
            capture_network: true,
            capture_audio: true,
            metro_port: Some(8081),
            loopback_proxy: false,
            inspect_data: true,
        }
    }

    #[test]
    fn omitted_tools_do_not_change_legacy_launch_or_native_installation() {
        assert_eq!(json!(ToolOptions::default()), json!({}));
        assert_eq!(json!(LaunchOptions::default()), json!({}));
        let only = ToolOptions {
            inspect_data: true,
            ..Default::default()
        };
        assert!(only.native().is_empty());
        let options = LaunchOptions {
            tools: full(),
            offline: Some(true),
            loopback_port: Some(8081),
            ..Default::default()
        };
        let fields = options.args(Path::new("Sample.app"), "build").unwrap();
        assert_eq!(ToolOptions::from_fields(&fields), Ok(full()));
        assert_eq!(fields["metro_port"], 8081);
        assert!(fields.get("tools").is_none());
        assert_eq!(json!(full().native()).get("inspect_data"), None);
        let mut copy = options;
        copy.offline = None;
        assert!(copy.args(Path::new("Sample.app"), "build").is_err());
    }

    #[test]
    fn tool_selection_requires_exact_types_and_one_offline_endpoint() {
        for key in ToolOptions::KEYS {
            for bad in [json!(null), json!("true"), json!(-1), json!({})] {
                let fields = json!({"offline":true,"loopback_port":8081, *key: bad});
                assert!(ToolOptions::from_fields(&fields).is_err(), "{key}");
            }
        }
        let mut both = full();
        both.loopback_proxy = true;
        assert!(both.validate(true, Some(8081)).is_err());
        both.metro_port = None;
        assert!(both.validate(true, None).is_err());
        assert!(both.validate(true, Some(0)).is_err());
        assert!(both.validate(true, Some(8081)).is_ok());
        assert!(both.validate(false, Some(8081)).is_err());
    }

    #[test]
    fn optional_commands_are_exactly_gated_in_both_directions() {
        let options = full();
        let mut hello = json!({"offline":true,"loopback_port":8081,
            "metro_app_id":"org.example.preview","fidelity":{},
            "commands":([wire::LIVE_READS, wire::LIVE_MUTATIONS].concat())});
        options.advertise(&mut hello);
        options.fidelity(&mut hello["fidelity"]);
        assert_eq!(validate_hello(&hello), Ok(options));
        let disabled = ToolOptions::default();
        for name in wire::LIVE_READS.iter().chain(wire::LIVE_MUTATIONS) {
            if command(name).is_none() {
                assert!(disabled.allows(name));
                continue;
            }
            assert!(!disabled.allows(name));
            assert!(options.allows(name));
            let mut bad = hello.clone();
            bad["commands"]
                .as_array_mut()
                .unwrap()
                .retain(|v| v != name);
            assert!(validate_hello(&bad).is_err(), "{name}");
            bad["commands"]
                .as_array_mut()
                .unwrap()
                .extend([json!(name), json!(name)]);
            assert!(validate_hello(&bad).is_err(), "{name}");
        }
        for (key, value) in options.levels() {
            let mut bad = hello.clone();
            bad["fidelity"][key] = if value.is_some() {
                Value::Null
            } else {
                json!("invented")
            };
            assert!(validate_hello(&bad).is_err(), "{key}");
        }
    }

    #[test]
    fn status_time_is_strict_bounded_chrome() {
        for text in ["0:09", "00:00", "9:41", "13:15", "23:59"] {
            assert!(wire::valid_status_time(text));
        }
        for text in [
            "0:0",
            "00:60",
            "24:00",
            "12:03 PM",
            "1:00\n",
            "-1:00",
            "０:１１",
            "1:23:45",
            "07:!0",
            "",
        ] {
            assert!(!wire::valid_status_time(text));
        }
    }
}
