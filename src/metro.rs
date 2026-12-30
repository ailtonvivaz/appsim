//! Opt-in observation of a React Native development bundle and process-local reload.
//! The inspector is a separate, privileged developer service. The engine never
//! dials it, forwards debugger commands or stores JavaScript console content.

use crate::{Control, Dispatch, Result, Submission, decode, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// App-specific Metro routing advertised by this generation's handshake.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Endpoint {
    pub port: u16,
    /// Runtime application ID. This can differ from the input bundle ID.
    pub app_id: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    /// No supported React Native runtime was visible at startup.
    Unavailable,
    /// No bundle load has been confirmed.
    Pending,
    /// React Native reported a file URL, including an embedded release bundle.
    Bundled,
    /// The last load was an iOS dev bundle on the authorized local port.
    Development,
    /// An unrecognized source, including a non-development network bundle.
    Other,
    Failed,
    Reloading,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Status {
    pub sequence: u64,
    pub state: State,
    /// Count of completed JavaScript loads in this app generation.
    pub revision: u64,
    pub can_reload: bool,
    /// Opaque generation-local hint. Confirm a live page before attaching.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inspector_device_id: Option<String>,
}

impl Status {
    /// Resolve one page in a fresh, bounded Metro /json/list response. Use
    /// the endpoint negotiated for the same running generation. Ambiguous
    /// and missing targets both return None.
    /// Return a constructed endpoint restricted to the caller's local port.
    pub fn inspector_endpoint(&self, endpoint: &Endpoint, pages: &Value) -> Option<String> {
        let port = endpoint.port;
        let device = self.inspector_device_id.as_deref()?;
        if self.state != State::Development
            || port == 0
            || self.revision == 0
            || endpoint.app_id.is_empty()
            || !wire::is_hex(device, 32)
        {
            return None;
        }
        let mut matches = pages.as_array()?.iter().filter(|page| {
            page["reactNative"]["logicalDeviceId"] == device && page["appId"] == endpoint.app_id
        });
        let page = matches.next()?;
        if matches.next().is_some() || page["type"] != "node" {
            return None;
        }
        let id = page["id"]
            .as_str()?
            .strip_prefix(device)?
            .strip_prefix('-')?;
        let number = id.parse::<u64>().ok()?;
        if number.to_string() != id {
            return None;
        }
        let url = format!("ws://127.0.0.1:{port}/inspector/debug?device={device}&page={number}");
        (page["webSocketDebuggerUrl"] == url).then_some(url)
    }
}

#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    match cmd {
        "metro" if fields.is_empty() => Ok(()),
        "metro_reload" if fields.len() == 1 && args["revision"].as_u64().is_some_and(|n| n > 0) => {
            Ok(())
        }
        _ => Err(invalid),
    }
}

#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_response");
    if reply["sequence"].as_u64().is_none_or(|n| n == 0) {
        return Err(invalid);
    }
    if cmd == "metro_reload"
        && reply["dispatched"] == true
        && reply.as_object().is_some_and(|fields| fields.len() == 2)
    {
        return Ok(());
    }
    if cmd != "metro" {
        return Err(invalid);
    }
    let status = Status::deserialize(reply).map_err(|_| invalid)?;
    if status.state != State::Development && status.can_reload {
        return Err(invalid);
    }
    if let Some(id) = reply.get("inspector_device_id")
        && (status.state != State::Development || !id.as_str().is_some_and(|s| wire::is_hex(s, 32)))
    {
        return Err(invalid);
    }
    match status.state {
        State::Unavailable | State::Pending if status.revision != 0 => Err(invalid),
        State::Bundled | State::Other | State::Development if status.revision == 0 => Err(invalid),
        _ => Ok(()),
    }
}

/// Returns the approved endpoint only for a complete opt-in handshake. Call
/// `Control::metro` to determine what JavaScript the app actually loaded.
pub fn negotiated(hello: &Value) -> Result<Option<Endpoint>> {
    let Some(port) = crate::tools::validate_hello(hello)?.metro_port else {
        return Ok(None);
    };
    let app_id = hello["metro_app_id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .ok_or_else(malformed)?;
    Ok(Some(Endpoint {
        port,
        app_id: app_id.into(),
    }))
}

impl Control {
    /// A non-consuming observation. This does not probe ports or attach an inspector.
    pub fn metro(&mut self) -> Result<Status> {
        decode(self.call("metro", "", json!({}))?)
    }

    /// Request a full reload of the observed revision in this process. Poll
    /// `metro` for a higher revision before assuming the reload completed.
    pub fn metro_reload(&mut self, ticket: &str, revision: u64) -> Result<Submission<Dispatch>> {
        self.dispatch("metro_reload", ticket, json!({"revision":revision}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handshake_binds_one_offline_port_and_both_commands() {
        let legacy = json!({"commands":["hello"],"fidelity":{}});
        assert_eq!(negotiated(&legacy).unwrap(), None);
        let hello = json!({"commands":["metro","metro_reload"], "offline":true,
            "loopback_port":8081, "metro_port":8081, "metro_app_id":"org.example",
            "fidelity":{"metro":"react_native_dev_server"}});
        assert_eq!(
            negotiated(&hello).unwrap(),
            Some(Endpoint {
                port: 8081,
                app_id: "org.example".into()
            })
        );
        for (key, value) in [
            ("commands", json!(["metro"])),
            ("commands", json!(["metro", "metro", "metro_reload"])),
            ("fidelity", json!({})),
            ("offline", json!(false)),
            ("loopback_port", json!(8082)),
            ("metro_port", json!(null)),
            ("metro_app_id", json!("")),
            ("metro_app_id", json!(false)),
        ] {
            let mut bad = hello.clone();
            bad[key] = value;
            assert!(negotiated(&bad).is_err());
        }
        for port in [0, 65536] {
            let mut bad = hello.clone();
            bad["metro_port"] = json!(port);
            bad["loopback_port"] = json!(port);
            assert!(negotiated(&bad).is_err());
        }
    }

    #[test]
    fn only_revision_may_cross_the_reload_boundary() {
        assert!(validate("metro", &json!({})).is_ok());
        assert!(validate("metro_reload", &json!({"revision":1})).is_ok());
        for bad in [
            json!(null),
            json!({"revision":0}),
            json!({"revision":-1}),
            json!({"revision":1.5}),
            json!({"revision":1, "port":8081}),
        ] {
            assert!(validate("metro", &bad).is_err());
            assert!(validate("metro_reload", &bad).is_err());
        }
        assert!(checked("metro_reload", &json!({"sequence":1,"dispatched":true})).is_ok());
        assert!(
            checked(
                "metro_reload",
                &json!({"sequence":1,"dispatched":true,"log":"x"})
            )
            .is_err()
        );
    }

    #[test]
    fn require_a_completed_development_load_for_inspector_or_reload() {
        let good = json!({"state":"development","sequence":1,"revision":1,"can_reload":true,
            "inspector_device_id":"a".repeat(32)});
        assert!(checked("metro", &good).is_ok());
        for (key, value) in [
            ("state", json!("bundled")),
            ("state", json!("unknown")),
            ("sequence", json!(0)),
            ("revision", json!(0)),
            ("url", json!("file:///main.jsbundle")),
            ("inspector_device_id", json!(null)),
            ("inspector_device_id", json!("wrong")),
        ] {
            let mut bad = good.clone();
            bad[key] = value;
            assert!(checked("metro", &bad).is_err());
        }
        let bundled = json!({"state":"bundled","sequence":1,"revision":1,"can_reload":false});
        assert!(checked("metro", &bundled).is_ok());
    }

    #[test]
    fn require_one_exact_fresh_inspector_page() {
        let device = "e".repeat(32);
        let status = Status {
            state: State::Development,
            sequence: 3,
            revision: 2,
            can_reload: true,
            inspector_device_id: Some(device.clone()),
        };
        let endpoint = format!("ws://127.0.0.1:8081/inspector/debug?device={device}&page=7");
        let page = json!({"appId":"org.example", "type":"node", "id":format!("{device}-7"),
            "reactNative":{"logicalDeviceId":device}, "webSocketDebuggerUrl":endpoint});
        let target = Endpoint {
            port: 8081,
            app_id: "org.example".into(),
        };
        let resolve = |pages| status.inspector_endpoint(&target, &pages);
        assert_eq!(resolve(json!([page])), Some(endpoint.clone()));
        assert!(resolve(json!([page, page])).is_none());
        for (key, value) in [
            ("id", json!("other-7")),
            ("appId", json!("other")),
            ("reactNative", json!({"logicalDeviceId":"f".repeat(32)})),
            (
                "webSocketDebuggerUrl",
                json!(endpoint.replace("8081", "8082")),
            ),
            (
                "webSocketDebuggerUrl",
                json!(endpoint.replace("127.0.0.1", "example.org")),
            ),
        ] {
            let mut other = page.clone();
            other[key] = value;
            assert!(resolve(json!([other])).is_none());
        }
    }
}
