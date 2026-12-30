//! Generation-local synthetic input. An application permission and the
//! engine's explicit opt-in are separate conditions.
use crate::{ClientError, Control, Dispatch, Result, Submission, decode, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CameraPosition {
    None,
    Front,
    Back,
}

/// Only observable state and cumulative counts. This type also defines
/// which fields the engine may forward from the native process.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub struct Camera {
    pub available: bool,
    pub running: bool,
    pub interrupted: bool,
    pub position: CameraPosition,
    pub authorized: bool,
    pub frames: u64,
    pub photos: u64,
    pub scans: u64,
    pub source: u8,
    pub qr_enabled: bool,
}

impl Camera {
    #[doc(hidden)]
    pub fn from_reply(value: Value, enabled: bool) -> Result<Self> {
        let state: Self = decode(value)?;
        if state.available != enabled
            || state.source > 3
            || (state.source == 0 && state.qr_enabled)
            || (!enabled
                && (state.running
                    || state.interrupted
                    || state.authorized
                    || state.position != CameraPosition::None
                    || state.frames != 0
                    || state.photos != 0
                    || state.scans != 0
                    || state.source != 1
                    || state.qr_enabled))
        {
            return Err(malformed());
        }
        Ok(state)
    }
}

/// Legacy engines lack the field. A partial or contradictory announcement
/// must never authorize sending a QR value to a control peer.
pub(super) fn negotiated(hello: &Value) -> Result<Option<bool>> {
    let Some(value) = hello.get("synthetic_camera") else {
        return Ok(None);
    };
    let enabled = value.as_bool().ok_or_else(malformed)?;
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    if (enabled && !crate::tools::simulation_supported(hello))
        || !commands.iter().any(|v| v == "camera")
        || commands.iter().any(|v| v == "camera_source") != enabled
    {
        return Err(malformed());
    }
    Ok(Some(enabled))
}

impl Control {
    /// Read the synthetic camera without revealing the configured QR text.
    pub fn camera(&mut self) -> Result<Camera> {
        let enabled = negotiated(&self.hello)?.ok_or_else(|| ClientError("unsupported".into()))?;
        Camera::from_reply(self.call("camera", "", json!({}))?, enabled)
    }

    /// Select source 1 or 2. Passing no text clears the QR overlay. A
    /// nonempty payload may contain at most 256 UTF-8 bytes and no NULs.
    pub fn camera_source(
        &mut self,
        ticket: &str,
        source: u8,
        qr: Option<&str>,
    ) -> Result<Submission<Dispatch>> {
        wire::camera_source(u64::from(source), qr)?;
        let mut args = json!({"source":source});
        if let Some(text) = qr {
            args["qr"] = text.into();
        }
        self.dispatch("camera_source", ticket, args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_and_disabled_engines_cannot_receive_camera_input() {
        let mut hello = json!({"commands":["hello","camera"]});
        assert_eq!(negotiated(&hello), Ok(None));
        hello["synthetic_camera"] = false.into();
        assert_eq!(negotiated(&hello), Ok(Some(false)));
        hello["commands"] = json!(["hello", "camera", "camera_source"]);
        assert_eq!(negotiated(&hello), Err(malformed()));
        hello["synthetic_camera"] = true.into();
        assert_eq!(negotiated(&hello), Err(malformed()));
        hello["offline"] = true.into();
        assert_eq!(negotiated(&hello), Ok(Some(true)));
        hello["synthetic_camera"] = "true".into();
        assert_eq!(negotiated(&hello), Err(malformed()));
    }

    #[test]
    fn project_only_camera_state_even_if_the_agent_echoes_input() {
        let mut report = json!({
            "available":true, "running":true, "interrupted":false, "position":"back",
            "authorized":true, "frames":17, "photos":2, "scans":1, "source":2, "qr_enabled":true
        });
        let expected = report.clone();
        report["qr"] = "fixture-value".into();
        report["geometry"] = json!({"extra":"fixture-value"});
        let state = Camera::from_reply(report.clone(), true).unwrap();
        assert_eq!(state.position, CameraPosition::Back);
        assert_eq!(json!(state), expected);
        assert!(!format!("{state:?}").contains("fixture-value"));
        assert_eq!(Camera::from_reply(report.clone(), false), Err(malformed()));
        for (field, bad) in [
            ("available", json!(false)),
            ("running", json!(null)),
            ("interrupted", json!(1)),
            ("position", json!("host")),
            ("authorized", json!("true")),
            ("frames", json!(-1)),
            ("photos", json!(1.5)),
            ("scans", json!("0")),
            ("source", json!(0)),
            ("source", json!(4)),
            ("qr_enabled", json!("false")),
        ] {
            let mut altered = report.clone();
            altered[field] = bad;
            assert_eq!(Camera::from_reply(altered, true), Err(malformed()));
        }
        let mut disabled = json!({
            "available":false, "running":false, "interrupted":false, "position":"none",
            "authorized":false, "frames":0, "photos":0, "scans":0, "source":1, "qr_enabled":false
        });
        assert!(
            !Camera::from_reply(disabled.clone(), false)
                .unwrap()
                .available
        );
        disabled["scans"] = 1.into();
        assert_eq!(Camera::from_reply(disabled, false), Err(malformed()));
    }
}
