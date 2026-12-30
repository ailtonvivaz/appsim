//! Offline, event-driven Core Motion samples and UIKit shake gestures.
use crate::{Control, Dispatch, PermissionState, Result, Submission, decode, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// Most recent synthetic inputs for this generation. Active flags include
/// both polling and callback subscribers with a current motion grant.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Motion {
    pub permission: PermissionState,
    /// Acceleration in g along the device's x, y and z axes.
    pub acceleration: Option<[f64; 3]>,
    /// Angular velocity in radians per second about the same axes.
    pub rotation_rate: Option<[f64; 3]>,
    pub accelerometer_active: bool,
    pub gyro_active: bool,
    /// Number of completed synthetic UIKit shake gestures.
    pub shakes: u64,
    pub sequence: u64,
}

fn vector(key: &str, value: &Value) -> bool {
    let limit = match key {
        "acceleration" => 16.0,
        "rotation_rate" => 100.0,
        _ => return false,
    };
    value.as_array().is_some_and(|axes| {
        axes.len() == 3
            && axes
                .iter()
                .all(|v| v.as_f64().is_some_and(|x| x.abs() <= limit))
    })
}

/// Validate wire arguments before recording or forwarding a command.
#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    let ok = match cmd {
        "motion" | "shake" => fields.is_empty(),
        "set_motion" => !fields.is_empty() && fields.iter().all(|(k, v)| vector(k, v)),
        _ => false,
    };
    ok.then_some(()).ok_or(invalid)
}

/// A non-granted report must have no sensor data or active streams.
#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_response");
    let fields = reply.as_object().ok_or(invalid)?;
    if reply["sequence"].as_u64().is_none_or(|seq| seq == 0) {
        return Err(invalid);
    }
    if matches!(cmd, "set_motion" | "shake") {
        return (fields.len() == 2 && reply["dispatched"] == true)
            .then_some(())
            .ok_or(invalid);
    }
    if cmd != "motion" || !reply["permission"].is_string() {
        return Err(invalid);
    }
    for key in ["acceleration", "rotation_rate"] {
        let sample = fields.get(key).ok_or(invalid)?;
        if !sample.is_null() && !vector(key, sample) {
            return Err(invalid);
        }
    }
    let state = Motion::deserialize(reply).map_err(|_| invalid)?;
    match state.permission {
        PermissionState::Granted => Ok(()),
        PermissionState::Denied | PermissionState::Undetermined
            if state.acceleration.is_none()
                && state.rotation_rate.is_none()
                && !state.accelerometer_active
                && !state.gyro_active =>
        {
            Ok(())
        }
        _ => Err(invalid),
    }
}

impl Control {
    /// Observe sensor state without starting an app subscription.
    pub fn motion(&mut self) -> Result<Motion> {
        decode(self.call("motion", "", json!({}))?)
    }

    /// Supply one or both vectors. Per-axis limits are ±16 g and ±100 rad/s.
    /// Omitted vectors retain their previous value and timestamp.
    pub fn set_motion(
        &mut self,
        ticket: &str,
        acceleration: Option<[f64; 3]>,
        rotation_rate: Option<[f64; 3]>,
    ) -> Result<Submission<Dispatch>> {
        let mut args = json!({});
        if let Some(v) = acceleration {
            args["acceleration"] = json!(v);
        }
        if let Some(v) = rotation_rate {
            args["rotation_rate"] = json!(v);
        }
        self.dispatch("set_motion", ticket, args)
    }

    /// Send one UIKit motion-began / motion-ended pair to the first responder.
    pub fn shake(&mut self, ticket: &str) -> Result<Submission<Dispatch>> {
        self.dispatch("shake", ticket, json!({}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_finite_exact_vectors_are_accepted() {
        for cmd in ["motion", "shake"] {
            assert!(validate(cmd, &json!({})).is_ok());
            assert!(validate(cmd, &json!({"acceleration":[1,2,3]})).is_err());
        }
        for args in [
            json!({"acceleration":[-16,0.1,16]}),
            json!({"rotation_rate":[100,-100,0]}),
            json!({"rotation_rate":[0,1,2],"acceleration":[3,4,5]}),
        ] {
            assert!(validate("set_motion", &args).is_ok());
        }
        for args in [
            json!({}),
            json!([]),
            json!({"acceleration":null}),
            json!({"rotation_rate":[0,1]}),
            json!({"rotation_rate":[0,0,1,2]}),
            json!({"rotation_rate":[0,"1",2]}),
            json!({"acceleration":[false,0,0]}),
            json!({"acceleration":[0,f64::NAN,0]}),
            json!({"rotation_rate":[f64::INFINITY,0,0]}),
            json!({"acceleration":[-16.01,0,0]}),
            json!({"acceleration":[1,0,0],"rotation_rate":[0,100.01,0]}),
            json!({"acceleration":[1,2,3],"timestamp":1}),
        ] {
            assert!(validate("set_motion", &args).is_err());
        }
    }

    #[test]
    fn reports_are_closed_and_permission_consistent() {
        let report = json!({"sequence":1,"permission":"granted","acceleration":[-1,1,0],
            "rotation_rate":null,"accelerometer_active":true,"gyro_active":false,"shakes":2});
        assert!(checked("motion", &report).is_ok());
        for (key, bad) in [
            ("permission", json!("denied")),
            ("permission", json!("once")),
            ("permission", json!({"granted":null})),
            ("sequence", json!(0)),
            ("accelerometer_active", json!(1)),
            ("shakes", json!(-1)),
            ("rotation_rate", json!([1, 2])),
            ("acceleration", json!([0, 0, 17])),
            ("extra", json!(true)),
        ] {
            let mut invalid = report.clone();
            invalid[key] = bad;
            assert!(checked("motion", &invalid).is_err());
        }
        let mut missing = report.clone();
        missing.as_object_mut().unwrap().remove("rotation_rate");
        assert!(checked("motion", &missing).is_err());
        let mut denied = report;
        denied["permission"] = "denied".into();
        denied["acceleration"] = Value::Null;
        assert!(checked("motion", &denied).is_err());
        denied["accelerometer_active"] = false.into();
        assert!(checked("motion", &denied).is_ok());
        assert!(checked("shake", &json!({"dispatched":true,"sequence":1})).is_ok());
        assert!(checked("set_motion", &json!({"dispatched":false,"sequence":1})).is_err());
    }

    #[test]
    fn inconsistent_advertisements_are_rejected() {
        let hello = json!({"commands":["motion", "set_motion", "shake"],"offline":true,"synthetic_motion":true,
            "fidelity":{"motion":"simulated"}});
        assert!(crate::tools::validate_hello(&hello).is_ok());
        for (field, bad) in [
            ("offline", json!(false)),
            ("synthetic_motion", json!(false)),
            ("synthetic_motion", Value::Null),
            ("fidelity", json!({"motion":"host"})),
            ("commands", json!(["motion", "set_motion"])),
            (
                "commands",
                json!(["motion", "shake", "set_motion", "shake"]),
            ),
        ] {
            let mut invalid = hello.clone();
            invalid[field] = bad;
            assert!(crate::tools::validate_hello(&invalid).is_err());
        }
    }
}
