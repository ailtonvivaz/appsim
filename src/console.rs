//! Optional, generation-local stdout and stderr observations. A fixed
//! vocabulary crosses the control channel. No app text is exposed.
use crate::{ClientError, Control, Result, decode, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::str::FromStr;

/// Thresholds are ordered from most verbose to most restrictive.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ConsoleLevel {
    Debug,
    Info,
    Warning,
    Error,
    Fault,
}

impl ConsoleLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Debug => "debug",
            Self::Info => "info",
            Self::Warning => "warning",
            Self::Error => "error",
            Self::Fault => "fault",
        }
    }

    /// Missing means disabled. Reject explicit null and non-string modes.
    #[doc(hidden)]
    pub fn requested(fields: &Value) -> wire::Result<Option<Self>> {
        fields
            .get("console_level")
            .map(|value| {
                let invalid = wire::Error("invalid_request");
                value.as_str().ok_or(invalid)?.parse().map_err(|_| invalid)
            })
            .transpose()
    }
}

impl FromStr for ConsoleLevel {
    type Err = ClientError;

    fn from_str(value: &str) -> Result<Self> {
        [
            Self::Debug,
            Self::Info,
            Self::Warning,
            Self::Error,
            Self::Fault,
        ]
        .into_iter()
        .find(|level| level.as_str() == value)
        .ok_or_else(|| ClientError("invalid_request".into()))
    }
}

// Serde's default unit enum decoder also accepts {"info":null}. An opt-in
// must always be a string, including in persisted configuration and status.
impl<'de> Deserialize<'de> for ConsoleLevel {
    fn deserialize<D: serde::Deserializer<'de>>(input: D) -> std::result::Result<Self, D::Error> {
        String::deserialize(input)?
            .parse()
            .map_err(serde::de::Error::custom)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ConsoleSource {
    Stdout,
    Stderr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ConsoleEvent {
    Ready,
    Action,
    Warning,
    Failure,
    Sample,
    Redacted,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub struct ConsoleEntry {
    pub id: u64,
    /// Time since capture began in this generation.
    pub elapsed_ms: u64,
    pub source: ConsoleSource,
    pub level: ConsoleLevel,
    pub inferred: bool,
    pub event: ConsoleEvent,
    pub truncated: bool,
}

impl ConsoleEntry {
    fn valid(self, minimum: ConsoleLevel) -> bool {
        let inferred_level = match self.source {
            ConsoleSource::Stdout => ConsoleLevel::Info,
            ConsoleSource::Stderr => ConsoleLevel::Error,
        };
        self.level >= minimum
            && (!self.inferred || self.level == inferred_level)
            && (!(self.inferred || self.truncated) || self.event == ConsoleEvent::Redacted)
    }
}

/// Non-consuming page from a bounded in-memory ring. Eviction counts include
/// previously read records and cannot measure losses before capture.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ConsolePage {
    pub sequence: u64,
    pub partial: bool,
    pub level: ConsoleLevel,
    /// First retained ID, or zero when the ring is empty.
    pub oldest: u64,
    /// Exclusive cursor for the next read. Unchanged on an empty page.
    pub next: u64,
    pub more: bool,
    pub overwritten: u64,
    pub expired: u64,
    pub entries: Vec<ConsoleEntry>,
}

impl ConsolePage {
    /// Shared projection for both sides of the public protocol. Bound the
    /// array before decoding and discard all unrecognized fields at both
    /// levels, including any raw message accidentally supplied by a peer.
    #[doc(hidden)]
    pub fn from_reply(value: Value, level: ConsoleLevel, after: u64, limit: u8) -> Result<Self> {
        let entries = wire::capture_entries(&value, after, limit, 64, 256)?;
        if entries
            .iter()
            .any(|entry| !entry["source"].is_string() || !entry["event"].is_string())
        {
            return Err(malformed());
        }
        let page: Self = decode(value)?;
        if page.level != level || !page.entries.iter().all(|entry| entry.valid(level)) {
            return Err(malformed());
        }
        Ok(page)
    }
}

pub(super) fn negotiated(hello: &Value) -> Result<Option<ConsoleLevel>> {
    let announced = hello["commands"]
        .as_array()
        .ok_or_else(malformed)?
        .iter()
        .any(|cmd| cmd == "console");
    let level = ConsoleLevel::requested(hello).map_err(|_| malformed())?;
    if announced != level.is_some() {
        return Err(malformed());
    }
    Ok(level)
}

impl Control {
    /// Read up to 64 events after an exclusive cursor. Start at zero on
    /// every generation. Requires launch opt-in and a driving credential.
    pub fn console(&mut self, after: u64, limit: u8) -> Result<ConsolePage> {
        self.read_console(json!({"after":after,"limit":limit}))
    }

    pub(super) fn read_console(&mut self, args: Value) -> Result<ConsolePage> {
        let (after, limit) = wire::console_query(&args)?;
        let level = negotiated(&self.hello)?.ok_or_else(|| ClientError("unsupported".into()))?;
        if self.can_drive()? != Some(true) {
            return Err(ClientError("denied".into()));
        }
        let value = self.exchange_live("console", "", args)?;
        ConsolePage::from_reply(value, level, after, limit)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report() -> Value {
        json!({"sequence":7, "partial":true, "level":"info","oldest":6,
        "next":7, "more":true,"overwritten":3,"expired":2,"entries":[
            {"id":6,"elapsed_ms":100,"source":"stdout","level":"info",
             "inferred":false,"event":"ready","truncated":false},
            {"id":7,"elapsed_ms":105,"source":"stderr","level":"error",
             "inferred":true,"event":"redacted","truncated":true}
        ]})
    }

    fn page(raw: Value) -> Result<ConsolePage> {
        ConsolePage::from_reply(raw, ConsoleLevel::Info, 0, 2)
    }

    #[test]
    fn console_is_opt_in_and_cannot_be_advertised_without_its_level() {
        assert!(
            json!(crate::LaunchOptions::default())
                .get("console_level")
                .is_none()
        );
        for level in ["debug", "info", "warning", "error", "fault"] {
            let options = crate::LaunchOptions {
                console_level: Some(level.parse().unwrap()),
                ..Default::default()
            };
            assert_eq!(json!(options), json!({"console_level":level}));
            assert_eq!(options.console_level.unwrap().as_str(), level);
            let hello = json!({"commands":["hello","console"], "console_level":level});
            assert_eq!(negotiated(&hello), Ok(options.console_level));
        }
        assert_eq!(negotiated(&json!({"commands":["hello"]})), Ok(None));
        assert!(serde_json::from_value::<ConsoleLevel>(json!({"info":null})).is_err());
        for hello in [
            json!({"commands":["console"]}),
            json!({"commands":["hello"],"console_level":"info"}),
            json!({"commands":["hello"],"console_level":null}),
            json!({"commands":["console"],"console_level":"other"}),
            json!({"commands":["console"],"console_level":true}),
            json!({"commands":["console"],"console_level":{"info":null}}),
        ] {
            assert_eq!(negotiated(&hello), Err(malformed()));
        }
    }

    #[test]
    fn projection_drops_unrecognized_fields_and_rejects_inconsistent_redaction() {
        let mut raw = report();
        raw["extra"] = "untrusted".into();
        raw["entries"][0]["message"] = json!({"value":"untrusted"});
        let projected = page(raw).unwrap();
        assert_eq!(json!(projected), report());
        assert!(!format!("{projected:?}").contains("untrusted"));
        for (index, key, bad) in [
            (0, "source", json!("untrusted")),
            (0, "event", json!("untrusted")),
            (0, "level", json!("untrusted")),
            (0, "level", json!("debug")),
            (0, "event", json!({"ready":null})),
            (0, "truncated", json!(true)),
            (0, "inferred", json!(true)),
            (1, "source", json!("stdout")),
            (1, "level", json!("warning")),
            (1, "event", json!("sample")),
            (1, "elapsed_ms", json!(99)),
            (1, "elapsed_ms", json!(60_100)),
            (1, "id", json!(8)),
        ] {
            let mut altered = report();
            altered["entries"][index][key] = bad;
            assert_eq!(page(altered), Err(malformed()));
        }
    }

    #[test]
    fn cursor_and_loss_counts_describe_one_bounded_snapshot() {
        let level = ConsoleLevel::Info;
        let valid = report();
        assert_eq!(
            ConsolePage::from_reply(valid.clone(), level, 5, 2),
            page(valid.clone())
        );
        for (after, limit) in [(0, 1), (0, 3), (6, 2), (u64::MAX, 2)] {
            assert_eq!(
                ConsolePage::from_reply(valid.clone(), level, after, limit),
                Err(malformed())
            );
        }
        for (key, bad) in [
            ("level", json!("debug")),
            ("sequence", json!(0)),
            ("partial", json!(false)),
            ("next", json!(6)),
            ("oldest", json!(0)),
            ("oldest", json!(5)),
            ("expired", json!(1)),
            ("overwritten", json!(u64::MAX)),
        ] {
            let mut altered = valid.clone();
            altered[key] = bad;
            assert_eq!(page(altered), Err(malformed()));
        }
        let mut empty = valid;
        empty["entries"] = json!([]);
        empty["more"] = false.into();
        empty["next"] = u64::MAX.into();
        assert_eq!(
            ConsolePage::from_reply(empty.clone(), level, u64::MAX, 64)
                .unwrap()
                .next,
            u64::MAX
        );
        empty["next"] = 0.into();
        assert_eq!(page(empty.clone()), Err(malformed()));
        empty["oldest"] = 0.into();
        assert!(page(empty).unwrap().entries.is_empty());
    }
}
