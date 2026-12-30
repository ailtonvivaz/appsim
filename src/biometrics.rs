//! Synthetic LocalAuthentication prompts in an explicitly offline test app.
//! No biometric material, credentials or localized prompt text cross this API.
use crate::{Control, Dispatch, Result, Submission, decode, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const MAX_PROMPT: u64 = (1 << 53) - 1;
const LOCKOUT: u8 = 5;

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum BiometricSensor {
    None,
    FaceId,
    TouchId,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum BiometricOutcome {
    Match,
    NonMatch,
    Cancel,
    Lockout,
}

/// State of one app generation. A zero prompt means there is no pending
/// evaluation. Only a nonzero prompt from this generation may be answered.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Biometrics {
    pub sensor: BiometricSensor,
    pub enrolled: bool,
    pub locked_out: bool,
    pub failures: u8,
    pub prompt: u64,
    pub sequence: u64,
}

/// Check the exact public arguments before forwarding a request to the app.
#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    let valid = match cmd {
        "biometrics" => fields.is_empty(),
        "biometric_enrollment" if fields.len() == 2 && args["sensor"].is_string() => {
            let sensor = BiometricSensor::deserialize(&args["sensor"]).map_err(|_| invalid)?;
            let enrolled = args["enrolled"].as_bool().ok_or(invalid)?;
            !enrolled || sensor != BiometricSensor::None
        }
        "biometric_response" if fields.len() == 2 && args["outcome"].is_string() => {
            BiometricOutcome::deserialize(&args["outcome"]).is_ok()
                && args["prompt"]
                    .as_u64()
                    .is_some_and(|id| (1..=MAX_PROMPT).contains(&id))
        }
        _ => false,
    };
    valid.then_some(()).ok_or(invalid)
}

/// Only a complete, internally consistent state may leave the app process.
#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_response");
    if cmd != "biometrics" || !reply["sensor"].is_string() {
        return Err(invalid);
    }
    let state = Biometrics::deserialize(reply).map_err(|_| invalid)?;
    if state.sequence == 0
        || state.prompt > MAX_PROMPT
        || state.failures > LOCKOUT
        || state.locked_out != (state.failures == LOCKOUT)
        || (state.enrolled && state.sensor == BiometricSensor::None)
        || (!state.enrolled && state.failures != 0)
        || (state.prompt != 0 && (!state.enrolled || state.locked_out))
    {
        return Err(invalid);
    }
    Ok(())
}

impl Control {
    /// As an owner or driver, observe enrollment, lockout and any pending prompt.
    pub fn biometrics(&mut self) -> Result<Biometrics> {
        decode(self.call("biometrics", "", json!({}))?)
    }

    /// Configure the simulated sensor and reset its failure count. An
    /// outstanding evaluation must finish before changing enrollment.
    pub fn biometric_enrollment(
        &mut self,
        ticket: &str,
        sensor: BiometricSensor,
        enrolled: bool,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch(
            "biometric_enrollment",
            ticket,
            json!({"sensor":sensor,"enrolled":enrolled}),
        )
    }

    /// Resolve one app-initiated evaluation. Dispatch does not imply the
    /// app has processed its asynchronous reply. Observe the app separately.
    pub fn biometric_response(
        &mut self,
        ticket: &str,
        prompt: u64,
        outcome: BiometricOutcome,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch(
            "biometric_response",
            ticket,
            json!({"prompt":prompt,"outcome":outcome}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_arguments_and_lossless_prompt_ids() {
        assert!(validate("biometrics", &json!({})).is_ok());
        assert!(validate("biometrics", &json!({"prompt":1})).is_err());
        assert!(validate("biometrics", &json!([])).is_err());
        for sensor in ["face_id", "touch_id", "none"] {
            assert!(
                validate(
                    "biometric_enrollment",
                    &json!({"sensor":sensor,"enrolled":false})
                )
                .is_ok()
            );
        }
        for args in [
            json!({"sensor":"none","enrolled":true}),
            json!({"sensor":"other","enrolled":false}),
            json!({"sensor":{"face_id":null},"enrolled":false}),
            json!({"sensor":"face_id","enrolled":1}),
            json!({"sensor":"touch_id","enrolled":true,"data":"extra"}),
            json!(["touch_id", true]),
        ] {
            assert!(validate("biometric_enrollment", &args).is_err());
        }
        for outcome in ["match", "non-match", "cancel", "lockout"] {
            assert!(
                validate(
                    "biometric_response",
                    &json!({"prompt":MAX_PROMPT,"outcome":outcome})
                )
                .is_ok()
            );
        }
        for prompt in [
            json!(0),
            json!(-1),
            json!(MAX_PROMPT + 1),
            json!(true),
            json!("1"),
            json!(1.0),
        ] {
            assert!(
                validate(
                    "biometric_response",
                    &json!({"prompt":prompt,"outcome":"match"})
                )
                .is_err()
            );
        }
        for args in [
            json!({"prompt":1,"outcome":"success"}),
            json!({"prompt":1,"outcome":{"match":null}}),
            json!({"prompt":1,"outcome":"match","reason":"extra"}),
        ] {
            assert!(validate("biometric_response", &args).is_err());
        }
    }

    #[test]
    fn incomplete_and_conflicting_hello_are_rejected() {
        use crate::{malformed, tools::validate_hello};
        const COMMANDS: [&str; 3] = ["biometrics", "biometric_enrollment", "biometric_response"];
        let mut hello = json!({"commands":["hello"],"fidelity":{}});
        assert!(!validate_hello(&hello).unwrap().synthetic_biometrics);
        hello["synthetic_biometrics"] = false.into();
        assert!(!validate_hello(&hello).unwrap().synthetic_biometrics);
        hello["commands"] = json!(COMMANDS);
        assert_eq!(validate_hello(&hello), Err(malformed()));
        hello["synthetic_biometrics"] = true.into();
        hello["offline"] = true.into();
        hello["fidelity"]["biometrics"] = "simulated".into();
        assert!(validate_hello(&hello).unwrap().synthetic_biometrics);
        for (key, value) in [
            ("offline", json!(false)),
            ("synthetic_biometrics", Value::Null),
            ("fidelity", json!({"biometrics":"native"})),
            ("commands", json!([COMMANDS[0], COMMANDS[1]])),
            (
                "commands",
                json!([COMMANDS[0], COMMANDS[1], COMMANDS[2], COMMANDS[2]]),
            ),
        ] {
            let mut bad = hello.clone();
            bad[key] = value;
            assert_eq!(validate_hello(&bad), Err(malformed()));
        }
    }

    #[test]
    fn no_private_fields_or_impossible_state() {
        let state = json!({"sensor":"face_id","enrolled":true,"locked_out":false,
            "failures":4,"prompt":1,"sequence":42});
        assert!(checked("biometrics", &state).is_ok());
        for (key, value) in [
            ("sensor", json!("none")),
            ("sensor", json!({"face_id":null})),
            ("enrolled", json!(false)),
            ("locked_out", json!(true)),
            ("failures", json!(LOCKOUT)),
            ("failures", json!(-1)),
            ("sequence", json!(0)),
            ("prompt", json!(MAX_PROMPT + 1)),
            ("reason", json!("unexpected")),
        ] {
            let mut bad = state.clone();
            bad[key] = value;
            assert!(checked("biometrics", &bad).is_err());
        }
        let mut locked = state;
        locked["locked_out"] = true.into();
        locked["failures"] = LOCKOUT.into();
        assert!(checked("biometrics", &locked).is_err());
        locked["prompt"] = 0.into();
        assert!(checked("biometrics", &locked).is_ok());
    }
}
