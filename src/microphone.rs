//! State-only observations of the synthetic microphone fixture.
use crate::{ClientError, Control, Result, decode, malformed};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum MicrophoneSource {
    #[default]
    Tone,
    Wav,
    Silence,
    Off,
}

/// A snapshot of this app generation's synthetic recorder. Permission is
/// observed separately through `Control::permissions`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Microphone {
    #[serde(default)]
    pub source: MicrophoneSource,
    #[serde(default)]
    pub repeat: bool,
    pub recording: bool,
    pub completed: u64,
    pub sequence: u64,
}

impl Microphone {
    fn from_reply(reply: Value) -> Result<Self> {
        let state: Self = decode(reply)?;
        if state.sequence == 0 || (state.repeat && state.source != MicrophoneSource::Wav) {
            return Err(malformed());
        }
        Ok(state)
    }
}

/// Legacy engines have no flag, command or fidelity entry. Do not send a
/// query on a contradictory or incomplete capability advertisement.
pub(crate) fn validate_hello(hello: &Value) -> Result<bool> {
    let enabled = match hello.get("synthetic_microphone") {
        None => false,
        Some(value) => value.as_bool().ok_or_else(malformed)?,
    };
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    let advertised = commands.iter().filter(|cmd| *cmd == "microphone").count();
    let fidelity = hello["fidelity"].get("microphone");
    if enabled {
        if !crate::tools::simulation_supported(hello)
            || advertised != 1
            || fidelity.and_then(Value::as_str) != Some("simulated")
        {
            return Err(malformed());
        }
    } else if advertised != 0 || fidelity.is_some() {
        return Err(malformed());
    }
    Ok(enabled)
}

impl Control {
    /// Read synthetic recorder activity without starting a recording,
    /// requesting permission or retrieving audio or file locations.
    pub fn microphone(&mut self) -> Result<Microphone> {
        if !validate_hello(&self.hello)? {
            return Err(ClientError("unsupported".into()));
        }
        Microphone::from_reply(self.call("microphone", "", json!({}))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn microphone_negotiation_requires_a_consistent_offline_advertisement() {
        let mut legacy = json!({"commands":["camera"],"fidelity":{}});
        assert_eq!(validate_hello(&legacy), Ok(false));
        legacy["synthetic_microphone"] = false.into();
        assert_eq!(validate_hello(&legacy), Ok(false));
        legacy["fidelity"]["microphone"] = "simulated".into();
        assert_eq!(validate_hello(&legacy), Err(malformed()));
        let active = json!({
            "offline":true,"synthetic_camera":true,"synthetic_microphone":true,
            "commands":["camera","camera_source","microphone"],"fidelity":{"microphone":"simulated"}
        });
        assert_eq!(validate_hello(&active), Ok(true));
        for (field, value) in [
            ("synthetic_microphone", Value::Null),
            ("synthetic_microphone", json!(1)),
            ("synthetic_microphone", json!(false)),
            ("offline", json!(false)),
            ("commands", json!(["camera"])),
            ("commands", json!(["microphone", "microphone"])),
            ("fidelity", json!({})),
            ("fidelity", json!({"microphone":"native"})),
        ] {
            let mut bad = active.clone();
            bad[field] = value;
            assert_eq!(validate_hello(&bad), Err(malformed()));
        }
    }

    #[test]
    fn microphone_reply_contains_only_typed_state_and_a_positive_sequence() {
        let initial = json!({"recording":false,"completed":0,"sequence":1});
        assert_eq!(
            Microphone::from_reply(initial.clone()).unwrap(),
            Microphone {
                source: MicrophoneSource::Tone,
                repeat: false,
                recording: false,
                completed: 0,
                sequence: 1
            }
        );
        for key in ["recording", "completed", "sequence"] {
            let mut bad = initial.clone();
            bad.as_object_mut().unwrap().remove(key);
            assert_eq!(Microphone::from_reply(bad), Err(malformed()));
        }
        for (key, value) in [
            ("recording", json!(1)),
            ("recording", Value::Null),
            ("completed", json!(-1)),
            ("completed", json!(1.0)),
            ("completed", json!("1")),
            ("sequence", json!(0)),
            ("path", json!("private")),
            ("audio", json!([])),
        ] {
            let mut bad = initial.clone();
            bad[key] = value;
            assert_eq!(Microphone::from_reply(bad), Err(malformed()));
        }
    }
}
