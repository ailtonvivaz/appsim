//! Foreground user-notification callbacks in one explicitly offline app.
//! The engine retains at most one tappable notification in memory. Payloads
//! never appear in the status or dispatch receipt.
use crate::{Control, Dispatch, Result, Submission, decode, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;

const MAX_DELIVERY: u64 = (1 << 53) - 1;

/// First completion of each callback wins. Presented means the app selected
/// a visual presentation option. No system banner or list is created.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UserNotificationState {
    Idle,
    Presenting,
    Presented,
    Suppressed,
    Responding,
    Responded,
    Expired,
    Exception,
    Revoked,
}

/// Current generation-local status. The two capability flags describe the
/// delegate's methods independently of permission and app lifecycle.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct UserNotifications {
    pub authorized: bool,
    pub can_present: bool,
    pub can_respond: bool,
    /// Zero before the first delivery. A response must name this exact ordinal.
    pub delivery: u64,
    pub state: UserNotificationState,
    pub sequence: u64,
}

/// Validate the exact shape and bounded, UTF-8 encoded payload.
#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    let valid = match cmd {
        "user_notifications" => fields.is_empty(),
        "deliver_notification" if fields.len() == 3 => {
            let title = args["title"].as_str().ok_or(invalid)?;
            let body = args["body"].as_str().ok_or(invalid)?;
            if title.len() > 128
                || body.len() > 1024
                || title.contains('\0')
                || body.contains('\0')
                || (title.trim().is_empty() && body.trim().is_empty())
                || serde_json::to_vec(args).map_err(|_| invalid)?.len() > 4096
            {
                return Err(invalid);
            }
            // Both delivery modes allow the same bounded string map and
            // reserve the entire system payload namespace.
            wire::background_notification(&json!({"data":args["data"]}))?;
            true
        }
        "respond_notification" if fields.len() == 1 => args["delivery"]
            .as_u64()
            .is_some_and(|ordinal| (1..=MAX_DELIVERY).contains(&ordinal)),
        _ => false,
    };
    valid.then_some(()).ok_or(invalid)
}

/// Validate native responses before forwarding or storing a receipt.
#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    use UserNotificationState::*;
    let invalid = wire::Error("invalid_response");
    let fields = reply.as_object().ok_or(invalid)?;
    if reply["sequence"].as_u64().is_none_or(|seq| seq == 0) {
        return Err(invalid);
    }
    match cmd {
        "user_notifications" if reply["state"].is_string() => {
            let status = UserNotifications::deserialize(reply).map_err(|_| invalid)?;
            if status.delivery > MAX_DELIVERY
                || (status.delivery == 0) != (status.state == Idle)
                || (!status.authorized
                    && matches!(status.state, Presenting | Presented | Responding))
            {
                return Err(invalid);
            }
            Ok(())
        }
        "deliver_notification" | "respond_notification"
            if fields.len() == 2 && reply["dispatched"] == true =>
        {
            Ok(())
        }
        _ => Err(invalid),
    }
}

/// A peer may omit this optional capability. Partial advertisements fail.
pub fn negotiated(hello: &Value) -> Result<bool> {
    Ok(crate::tools::validate_hello(hello)?.synthetic_notifications)
}

impl Control {
    /// Observe callback availability and the latest delivery without consuming it.
    pub fn user_notifications(&mut self) -> Result<UserNotifications> {
        decode(self.call("user_notifications", "", json!({}))?)
    }

    /// Dispatch a local foreground notification to the current delegate.
    /// The title and body accept up to 128 and 1024 UTF-8 bytes respectively.
    /// Observe the delegate's decision via user_notifications before tapping.
    pub fn deliver_notification(
        &mut self,
        ticket: &str,
        title: &str,
        body: &str,
        data: &BTreeMap<String, String>,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch(
            "deliver_notification",
            ticket,
            json!({"title":title,"body":body,"data":data}),
        )
    }

    /// Simulate the default action on one presented delivery. A replacement
    /// notification, revocation or completed tap invalidates the ordinal.
    pub fn respond_notification(
        &mut self,
        ticket: &str,
        delivery: u64,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch("respond_notification", ticket, json!({"delivery":delivery}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::malformed;

    #[test]
    fn payload_and_ordinal_boundaries() {
        let deliver = |args: Value| validate("deliver_notification", &args);
        let base = json!({"title":"", "body":"Hello", "data":{"item":""}});
        let overhead = serde_json::to_vec(&base).unwrap().len();
        let mut large = base.clone();
        large["data"]["item"] = "a".repeat(4096 - overhead).into();
        assert!(deliver(large.clone()).is_ok());
        large["data"]["item"] = "a".repeat(4097 - overhead).into();
        assert!(deliver(large).is_err());
        assert!(deliver(json!({"title":"é".repeat(64), "body":"", "data":{}})).is_ok());
        for (key, value) in [
            ("body", json!(" \n\t")),
            ("title", json!("é".repeat(65))),
            ("title", json!(null)),
            ("body", json!("a".repeat(1025))),
            ("body", json!("a\0")),
            ("data", json!({"aps":"forbidden"})),
            ("data", json!({"example":false})),
            ("data", json!({"":"invalid"})),
            ("data", json!([])),
            ("badge", json!(1)),
            ("sound", json!("default")),
        ] {
            let mut bad = base.clone();
            bad[key] = value;
            assert!(deliver(bad).is_err());
        }
        assert!(validate("user_notifications", &json!({})).is_ok());
        assert!(validate("user_notifications", &json!({"data":{}})).is_err());
        assert!(validate("respond_notification", &json!({"delivery":MAX_DELIVERY})).is_ok());
        for value in [
            json!(0),
            json!(-1),
            json!(MAX_DELIVERY + 1),
            json!("1"),
            json!(1.0),
            json!(true),
        ] {
            assert!(validate("respond_notification", &json!({"delivery":value})).is_err());
        }
        assert!(
            validate(
                "respond_notification",
                &json!({"delivery":1, "action":"other"})
            )
            .is_err()
        );
    }

    #[test]
    fn reject_stale_or_ambiguous_advertisements() {
        const COMMANDS: [&str; 3] = [
            "user_notifications",
            "deliver_notification",
            "respond_notification",
        ];
        let mut hello = json!({"commands":["hello"],"fidelity":{}});
        assert_eq!(negotiated(&hello), Ok(false));
        hello["synthetic_notifications"] = false.into();
        assert_eq!(negotiated(&hello), Ok(false));
        hello["commands"] = json!(COMMANDS);
        assert_eq!(negotiated(&hello), Err(malformed()));
        hello["synthetic_notifications"] = true.into();
        hello["offline"] = true.into();
        hello["fidelity"]["user_notifications"] = "simulated".into();
        assert_eq!(negotiated(&hello), Ok(true));
        for (key, value) in [
            ("offline", json!(false)),
            ("synthetic_notifications", Value::Null),
            ("fidelity", json!({"user_notifications":"native"})),
            ("commands", json!([COMMANDS[0], COMMANDS[1]])),
            (
                "commands",
                json!([COMMANDS[0], COMMANDS[1], COMMANDS[2], COMMANDS[2]]),
            ),
        ] {
            let mut bad = hello.clone();
            bad[key] = value;
            assert_eq!(negotiated(&bad), Err(malformed()));
        }
    }

    #[test]
    fn status_and_receipts_never_admit_payload_or_impossible_states() {
        let status = json!({"authorized":true,"can_present":true,"can_respond":false,
            "delivery":1,"state":"presented","sequence":42});
        assert!(checked("user_notifications", &status).is_ok());
        for (key, value) in [
            ("authorized", json!(false)),
            ("can_present", json!(1)),
            ("state", json!("idle")),
            ("state", json!({"presented":null})),
            ("state", json!("other")),
            ("sequence", json!(0)),
            ("delivery", json!(0)),
            ("delivery", json!(MAX_DELIVERY + 1)),
            ("data", json!("unexpected")),
        ] {
            let mut bad = status.clone();
            bad[key] = value;
            assert!(checked("user_notifications", &bad).is_err());
        }
        for cmd in ["deliver_notification", "respond_notification"] {
            assert!(checked(cmd, &json!({"dispatched":true,"sequence":1})).is_ok());
            for bad in [
                json!({"dispatched":true}),
                json!({"dispatched":false,"sequence":1}),
                json!({"dispatched":true,"sequence":1,"title":"secret"}),
                json!({"dispatched":true,"sequence":1.0}),
            ] {
                assert!(checked(cmd, &bad).is_err());
            }
        }
    }
}
