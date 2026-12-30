//! Offline Core Bluetooth central simulation with one read-only Battery Service.
use crate::{Control, Dispatch, Result, Submission, decode, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum BluetoothState {
    PoweredOn,
    PoweredOff,
}

/// A generation-local snapshot. Activity flags aggregate all live central
/// managers. No identifiers, advertisement payloads or host state are exposed.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Bluetooth {
    pub state: BluetoothState,
    pub battery: u8,
    pub scanning: bool,
    pub connected: bool,
    pub discoveries: u64,
    pub reads: u64,
    pub sequence: u64,
}

/// Validate only the public command payload, before adding transport fields.
#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    match cmd {
        "bluetooth" if fields.is_empty() => Ok(()),
        "set_bluetooth"
            if !fields.is_empty()
                && fields.iter().all(|(key, value)| match key.as_str() {
                    "state" => value.is_string() && BluetoothState::deserialize(value).is_ok(),
                    "battery" => value.as_u64().is_some_and(|n| n <= 100),
                    _ => false,
                }) =>
        {
            Ok(())
        }
        _ => Err(invalid),
    }
}

/// Receipts from the agent contain a fresh dispatch, never a prior ticket.
#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_response");
    if !reply.is_object() || reply["sequence"].as_u64().is_none_or(|n| n == 0) {
        return Err(invalid);
    }
    match cmd {
        "bluetooth" => {
            let status = Bluetooth::deserialize(reply).map_err(|_| invalid)?;
            if status.battery > 100
                || !reply["state"].is_string()
                || (status.state == BluetoothState::PoweredOff
                    && (status.scanning || status.connected))
            {
                return Err(invalid);
            }
            Ok(())
        }
        "set_bluetooth"
            if reply["dispatched"] == true
                && reply.as_object().is_some_and(|fields| fields.len() == 2) =>
        {
            Ok(())
        }
        _ => Err(invalid),
    }
}

impl Control {
    /// Observe the simulated central and battery, without starting a scan.
    pub fn bluetooth(&mut self) -> Result<Bluetooth> {
        decode(self.call("bluetooth", "", json!({}))?)
    }

    /// Set power and/or the next Battery Level read (0 through 100).
    /// Powering off cancels pending operations and disconnects active peers.
    pub fn set_bluetooth(
        &mut self,
        ticket: &str,
        state: Option<BluetoothState>,
        battery: Option<u8>,
    ) -> Result<Submission<Dispatch>> {
        let mut args = json!({});
        if let Some(state) = state {
            args["state"] = json!(state);
        }
        if let Some(battery) = battery {
            args["battery"] = battery.into();
        }
        self.dispatch("set_bluetooth", ticket, args)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn power_and_battery_are_bounded_and_host_free() {
        assert!(validate("bluetooth", &json!({})).is_ok());
        for value in [
            json!({"state": "powered_on"}),
            json!({"state": "powered_off", "battery": 100}),
            json!({"battery": 0}),
        ] {
            assert!(validate("set_bluetooth", &value).is_ok());
            assert!(validate("bluetooth", &value).is_err());
        }
        for value in [
            json!(null),
            json!([]),
            json!({}),
            json!({"battery":null}),
            json!({"battery":1.0}),
            json!({"battery":false}),
            json!({"battery":-1}),
            json!({"battery":101}),
            json!({"state":"on"}),
            json!({"state":null}),
            json!({"state":{"powered_on":null}}),
            json!({"battery":20,"scan":true}),
        ] {
            assert_eq!(
                validate("set_bluetooth", &value),
                Err(wire::Error("invalid_request"))
            );
        }
    }

    #[test]
    fn accept_only_coherent_snapshots_and_dispatches() {
        let value = json!({"state":"powered_off","battery":75,"scanning":false,
            "connected":false,"discoveries":2,"reads":3,"sequence":7});
        assert!(checked("bluetooth", &value).is_ok());
        for (field, bad) in [
            ("state", json!("unknown")),
            ("scanning", json!(true)),
            ("connected", json!(true)),
            ("battery", json!(101)),
            ("reads", json!(1.0)),
            ("discoveries", json!(-1)),
            ("address", json!("sensitive")),
            ("sequence", json!(0)),
        ] {
            let mut reply = value.clone();
            reply[field] = bad;
            assert!(checked("bluetooth", &reply).is_err());
        }
        assert!(checked("set_bluetooth", &json!({"sequence":1,"dispatched":true})).is_ok());
        for bad in [
            json!({"sequence":1,"dispatched":true,"extra":1}),
            json!({"sequence":1,"dispatched":false}),
            json!({"dispatched":true}),
            json!({"sequence":-1,"dispatched":true}),
            json!({"sequence":0,"dispatched":true}),
        ] {
            assert!(checked("set_bluetooth", &bad).is_err());
        }
    }

    #[test]
    fn require_both_commands_offline_and_simulated_fidelity() {
        let active = json!({"offline":true,"synthetic_bluetooth":true,
            "commands":["bluetooth","set_bluetooth"],"fidelity":{"bluetooth":"simulated"}});
        use crate::tools::validate_hello;
        assert!(validate_hello(&active).unwrap().synthetic_bluetooth);
        assert!(
            !validate_hello(&json!({"commands":[]}))
                .unwrap()
                .synthetic_bluetooth
        );
        for (key, bad) in [
            ("offline", json!(false)),
            ("synthetic_bluetooth", json!(false)),
            ("synthetic_bluetooth", json!(1)),
            ("fidelity", json!({"bluetooth":"native"})),
            ("commands", json!(["bluetooth"])),
            ("commands", json!(["set_bluetooth"])),
            (
                "commands",
                json!(["bluetooth", "set_bluetooth", "bluetooth"]),
            ),
        ] {
            let mut hello = active.clone();
            hello[key] = bad;
            assert_eq!(validate_hello(&hello), Err(crate::malformed()));
        }
    }
}
