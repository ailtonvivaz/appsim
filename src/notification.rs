//! Data-only background callbacks in a simulated app process.
//! The engine does not register this process for remote notifications.
use crate::{ClientError, Control, Dispatch, Result, Submission, decode, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// First completion for the most recent delivery. An expired request can no
/// longer update the result, even if the app kept its completion handler.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NotificationResult {
    Idle,
    Pending,
    NewData,
    NoData,
    Failed,
    Expired,
    InvalidResult,
    Exception,
}

/// A single generation-local observation. The data supplied by the driver
/// is intentionally absent. Availability describes the current delegate.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct NotificationStatus {
    pub available: bool,
    pub deliveries: u64,
    pub result: NotificationResult,
}

impl NotificationStatus {
    #[doc(hidden)]
    pub fn from_reply(value: Value) -> Result<Self> {
        let status: Self = decode(value)?;
        if (status.deliveries == 0) != (status.result == NotificationResult::Idle) {
            return Err(malformed());
        }
        Ok(status)
    }
}

impl Control {
    pub(super) fn validate_notification(
        &self,
        cmd: &str,
        ticket: &str,
        args: &Value,
    ) -> Result<()> {
        let invalid = || ClientError("invalid_request".into());
        if cmd == "background_notification" {
            wire::background_notification(args)?;
            if !wire::is_hex(ticket, 32) {
                return Err(invalid());
            }
        } else if !ticket.is_empty() || args.as_object().is_none_or(|fields| !fields.is_empty()) {
            return Err(invalid());
        }
        let commands = self.hello["commands"].as_array().ok_or_else(malformed)?;
        if !commands.iter().any(|v| v == cmd) {
            return Err(ClientError("unsupported".into()));
        }
        if !crate::tools::simulation_supported(&self.hello)
            || self.hello["fidelity"]["background_notification"] != "simulated_fetch"
            || !["background_notification", "notification_status"]
                .iter()
                .all(|name| commands.iter().filter(|value| *value == name).count() == 1)
        {
            return Err(malformed());
        }
        if cmd == "background_notification" && self.can_drive()? != Some(true) {
            return Err(ClientError("denied".into()));
        }
        Ok(())
    }

    /// Deliver one synthetic silent notification to a running app after
    /// moving it to the background. The receipt confirms dispatch only.
    pub fn background_notification(
        &mut self,
        ticket: &str,
        data: &BTreeMap<String, String>,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch("background_notification", ticket, json!({"data":data}))
    }

    /// Read the result without consuming it or exposing notification values.
    pub fn notification_status(&mut self) -> Result<NotificationStatus> {
        NotificationStatus::from_reply(self.call("notification_status", "", json!({}))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn silent_data_excludes_system_fields_and_bounds_the_encoded_payload() {
        let validate = wire::background_notification;
        for bad in [
            json!({}),
            json!({"data":[], "extra":true}),
            json!({"data":{}, "other":false}),
            json!({"data":{"aps":{"alert":"test"}}}),
            json!({"data":{"aps":"test"}}),
            json!({"data":{"":"x"}}),
            json!({"data":{"a":1}}),
            json!({"data":{"a":true}}),
            json!({"data":{"a":"\0"}}),
            json!({"data":{"a":"\n".repeat(2048)}}),
        ] {
            assert_eq!(validate(&bad), Err(wire::Error("invalid_request")));
        }
        let fields: BTreeMap<_, _> = (0..65).map(|i| (i.to_string(), "a")).collect();
        assert!(validate(&json!({"data":fields})).is_err());
        assert!(validate(&json!({"data":{"example":"Olá"}})).is_ok());
        let overhead = serde_json::to_vec(&json!({"aps":{"content-available":1},"a":""}))
            .unwrap()
            .len();
        assert!(validate(&json!({"data":{"a":"A".repeat(4096 - overhead)}})).is_ok());
        assert!(validate(&json!({"data":{"a":"A".repeat(4097 - overhead)}})).is_err());
    }

    #[test]
    fn project_only_the_known_result_and_counters() {
        let value = json!({"available":true, "deliveries":1, "result":"no_data"});
        let mut extra = value.clone();
        extra["data"] = "sensitive".into();
        assert_eq!(json!(NotificationStatus::from_reply(extra).unwrap()), value);
        for (field, bad) in [
            ("available", json!("true")),
            ("deliveries", json!(0)),
            ("deliveries", json!(-1)),
            ("result", json!("idle")),
            ("result", json!("unexpected")),
        ] {
            let mut v = value.clone();
            v[field] = bad;
            assert_eq!(NotificationStatus::from_reply(v), Err(malformed()));
        }
    }
}
