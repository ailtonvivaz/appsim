//! Read-only counts for the synthetic records visible to a trusted offline app.
use crate::{Control, Result, decode, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const COMMAND: &str = "sample_libraries";

/// One snapshot of the app's current grants. Calendar counts events.
/// A limited calendar grant allows writes only and exposes no events.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct SampleLibraries {
    pub contacts: u8,
    pub calendar: u8,
    pub photos: u8,
    pub sequence: u64,
}

#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    if cmd == COMMAND && args.as_object().is_some_and(|fields| fields.is_empty()) {
        Ok(())
    } else {
        Err(wire::Error("invalid_request"))
    }
}

#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_response");
    if cmd != COMMAND || !reply.is_object() {
        return Err(invalid);
    }
    let state = SampleLibraries::deserialize(reply).map_err(|_| invalid)?;
    if state.sequence == 0
        || state.contacts > 2
        || !matches!(state.calendar, 0 | 2)
        || state.photos > 2
    {
        return Err(invalid);
    }
    Ok(())
}

impl Control {
    /// Observe visible sample counts without a ticket or a permission prompt.
    pub fn sample_libraries(&mut self) -> Result<SampleLibraries> {
        decode(self.call(COMMAND, "", json!({}))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_counts_for_a_recognized_read_can_cross_the_wire() {
        assert!(validate(COMMAND, &json!({})).is_ok());
        assert!(validate("other", &json!({})).is_err());
        for args in [json!(null), json!([]), json!({"photos":2})] {
            assert!(validate(COMMAND, &args).is_err());
        }
        let reply = json!({"contacts":1,"calendar":0,"photos":2,"sequence":1});
        assert!(checked(COMMAND, &reply).is_ok());
        assert!(checked("other", &reply).is_err());
        assert!(checked(COMMAND, &json!([1, 0, 2, 1])).is_err());
        for (key, value) in [
            ("contacts", json!(false)),
            ("contacts", json!(3)),
            ("photos", json!(2.0)),
            ("photos", json!(-1)),
            ("calendar", json!(1)),
            ("sequence", json!(0)),
            ("records", json!([])),
        ] {
            let mut bad = reply.clone();
            bad[key] = value;
            assert!(checked(COMMAND, &bad).is_err());
        }
        for field in reply.as_object().unwrap().keys() {
            let mut bad = reply.clone();
            bad.as_object_mut().unwrap().remove(field);
            assert!(checked(COMMAND, &bad).is_err());
        }
    }

    #[test]
    fn simulation_requires_explicit_offline_advertisement() {
        let negotiated = |hello: &Value| {
            crate::tools::validate_hello(hello).map(|options| options.sample_libraries)
        };
        assert_eq!(negotiated(&json!({"commands":[]})), Ok(false));
        let valid = json!({"commands":[COMMAND],"sample_libraries":true,"offline":true,
            "fidelity":{"sample_libraries":"partial"}});
        assert_eq!(negotiated(&valid), Ok(true));
        for (key, value) in [
            ("offline", json!(false)),
            (COMMAND, json!(false)),
            (COMMAND, json!(1)),
            ("commands", json!([])),
            ("commands", json!([COMMAND, COMMAND])),
            ("fidelity", json!({"sample_libraries":"native"})),
        ] {
            let mut bad = valid.clone();
            bad[key] = value;
            assert_eq!(negotiated(&bad), Err(crate::malformed()));
        }
    }
}
