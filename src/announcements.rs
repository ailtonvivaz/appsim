//! Opt-in, generation-local accessibility announcements. The text can include
//! sensitive app content. Only a driver or owner can request a page.
use crate::{ClientError, Control, Result, decode, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fmt;

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct Announcement {
    pub id: u64,
    pub elapsed_ms: u64,
    /// Explicitly requested app text. Omitted from debug formatting.
    pub text: String,
    pub truncated: bool,
}

impl fmt::Debug for Announcement {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Announcement")
            .field("id", &self.id)
            .field("elapsed_ms", &self.elapsed_ms)
            .field("truncated", &self.truncated)
            .finish_non_exhaustive()
    }
}

/// Non-consuming snapshot of the most recent 64 announcements, retained for
/// at most 60 seconds. Discard the cursor when the generation changes.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct AnnouncementPage {
    pub sequence: u64,
    pub partial: bool,
    /// Zero when the ring is empty.
    pub oldest: u64,
    /// Exclusive cursor for a subsequent read, unchanged on an empty page.
    pub next: u64,
    pub more: bool,
    pub overwritten: u64,
    pub expired: u64,
    pub entries: Vec<Announcement>,
}

impl AnnouncementPage {
    /// Project both native and public responses onto this exact schema.
    /// Avoid putting peer-supplied content into errors or diagnostic output.
    #[doc(hidden)]
    pub fn from_reply(value: Value, after: u64, limit: u8) -> Result<Self> {
        let entries = wire::capture_entries(&value, after, limit, 16, 64)?;
        if entries.iter().any(|entry| {
            entry["text"]
                .as_str()
                .is_none_or(|text| text.is_empty() || text.len() > 512 || text.contains('\0'))
        }) {
            return Err(malformed());
        }
        decode(value)
    }
}

pub(super) fn negotiated(hello: &Value) -> Result<bool> {
    let advertised = hello["commands"]
        .as_array()
        .ok_or_else(malformed)?
        .iter()
        .any(|cmd| cmd == "announcements");
    match (
        advertised,
        hello.get("capture_announcements"),
        hello["fidelity"].get("announcements"),
    ) {
        (false, None, None) => Ok(false),
        (true, Some(Value::Bool(true)), Some(mode)) if mode == "partial" => Ok(true),
        _ => Err(malformed()),
    }
}

impl Control {
    /// Read at most 16 announcement texts after an exclusive cursor. Start
    /// at zero and treat the result as sensitive, even for truncated text.
    pub fn announcements(&mut self, after: u64, limit: u8) -> Result<AnnouncementPage> {
        self.read_announcements(json!({"after":after,"limit":limit}))
    }

    pub(super) fn read_announcements(&mut self, args: Value) -> Result<AnnouncementPage> {
        let (after, limit) = wire::announcement_query(&args)?;
        if !negotiated(&self.hello)? {
            return Err(ClientError("unsupported".into()));
        }
        if self.can_drive()? != Some(true) {
            return Err(ClientError("denied".into()));
        }
        let value = self.exchange_live("announcements", "", args)?;
        AnnouncementPage::from_reply(value, after, limit)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report() -> Value {
        json!({"sequence":9,"partial":true,"oldest":6,"next":7,"more":true,
        "overwritten":3,"expired":2,"entries":[
            {"id":6,"elapsed_ms":100,"text":"sensitive sample","truncated":false},
            {"id":7,"elapsed_ms":105,"text":"é".repeat(256),"truncated":true}
        ]})
    }

    fn page(value: Value) -> Result<AnnouncementPage> {
        AnnouncementPage::from_reply(value, 0, 2)
    }

    #[test]
    fn legacy_peers_are_disabled_and_all_opt_in_markers_must_agree() {
        assert_eq!(negotiated(&json!({"commands":["hello"]})), Ok(false));
        let active = json!({"commands":["hello","announcements"],"capture_announcements":true,
            "fidelity":{"announcements":"partial"}});
        assert_eq!(negotiated(&active), Ok(true));
        for (key, value) in [
            ("commands", json!(["hello"])),
            ("capture_announcements", json!(false)),
            ("capture_announcements", json!("true")),
            ("capture_announcements", Value::Null),
            ("fidelity", json!({})),
            ("fidelity", json!({"announcements":"exact"})),
        ] {
            let mut wrong = active.clone();
            wrong[key] = value;
            assert_eq!(negotiated(&wrong), Err(malformed()));
        }
        let mut missing = active;
        missing
            .as_object_mut()
            .unwrap()
            .remove("capture_announcements");
        assert_eq!(negotiated(&missing), Err(malformed()));
    }

    #[test]
    fn only_explicit_reads_expose_bounded_text_and_only_the_expected_fields() {
        let mut raw = report();
        raw["untrusted"] = json!("extra");
        raw["entries"][0]["raw"] = json!("extra");
        let projected = page(raw).unwrap();
        assert_eq!(json!(projected), report());
        assert!(!format!("{projected:?}").contains("sensitive sample"));
        for entry in &projected.entries {
            assert!(!format!("{entry:?}").contains(&entry.text));
        }
        for text in [
            json!(""),
            json!("a\0b"),
            json!("é".repeat(256) + "x"),
            json!(["sensitive sample"]),
            Value::Null,
        ] {
            let mut wrong = report();
            wrong["entries"][0]["text"] = text;
            assert_eq!(page(wrong), Err(malformed()));
        }
        let mut wrong = report();
        wrong["entries"][1]["truncated"] = json!(1);
        assert_eq!(page(wrong), Err(malformed()));
    }

    #[test]
    fn announcement_pages_reject_unreachable_cursors_and_expired_spans() {
        for (after, limit) in [(0, 0), (0, 1), (0, 3), (0, 17), (6, 2), (u64::MAX, 2)] {
            assert_eq!(
                AnnouncementPage::from_reply(report(), after, limit),
                Err(malformed())
            );
        }
        for (field, value) in [("elapsed_ms", 99), ("elapsed_ms", 60_100), ("id", 8)] {
            let mut wrong = report();
            wrong["entries"][1][field] = value.into();
            assert_eq!(page(wrong), Err(malformed()));
        }
        let mut single = json!({"sequence":1,"partial":true,"oldest":1,"next":64,"more":false,
        "overwritten":0,"expired":0,"entries":[
            {"id":64,"elapsed_ms":0,"text":"example","truncated":false}
        ]});
        let read = |raw: &Value, after| AnnouncementPage::from_reply(raw.clone(), after, 1);
        assert_eq!(read(&single, 63).unwrap().next, 64);
        single["more"] = true.into();
        assert_eq!(read(&single, 63), Err(malformed()));
        single["more"] = false.into();
        single["next"] = 65.into();
        single["entries"][0]["id"] = 65.into();
        assert_eq!(read(&single, 64), Err(malformed()));

        for key in ["oldest", "next"] {
            single[key] = u64::MAX.into();
        }
        single["entries"][0]["id"] = u64::MAX.into();
        single["expired"] = (u64::MAX - 1).into();
        assert_eq!(read(&single, 0).unwrap().next, u64::MAX);
        single["more"] = true.into();
        assert_eq!(read(&single, 0), Err(malformed()));
        single["more"] = false.into();
        single["entries"] = json!([]);
        assert!(read(&single, u64::MAX).unwrap().entries.is_empty());
        single["overwritten"] = 2.into();
        assert_eq!(read(&single, u64::MAX), Err(malformed()));
    }
}
