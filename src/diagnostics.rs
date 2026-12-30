//! Process counters, main queue probes and opt-in events for one generation.
//! No application-supplied message strings are part of this protocol.
use crate::{ConsoleLevel, Control, Result, decode, wire};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

const INVALID: wire::Error = wire::Error("invalid_request");
const MALFORMED: wire::Error = wire::Error("invalid_response");
const PAGE_SIZE: u64 = 64;
const CAPACITY: u64 = 256;
const RETENTION_MS: u64 = 60_000;
const STALL_MS: u64 = 500;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FrameSource {
    /// CADisplayLink callbacks on the main run loop. A callback can occur
    /// with no visual changes, or stop when the window is hidden.
    DisplayLink,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum MainState {
    Starting,
    Responsive,
    Stalled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Diagnostics {
    pub sequence: u64,
    /// Monotonic time since installation, excluding host sleep.
    pub elapsed_ms: u64,
    /// Cumulative CPU counters for all threads of this app process.
    pub cpu_user_us: u64,
    pub cpu_system_us: u64,
    pub resident_bytes: u64,
    pub footprint_bytes: u64,
    pub frame_source: FrameSource,
    pub frame_ticks: u64,
    pub frame_window_ms: u64,
    pub frame_window_ticks: u64,
    pub main_state: MainState,
    /// Age of the outstanding probe, or the most recent completed latency.
    pub main_delay_ms: u64,
    pub stalls: u64,
    pub longest_stall_ms: u64,
}

impl Diagnostics {
    /// Pass an earlier reading from the same generation. One fully busy
    /// core measures 100%. Samples with no positive interval return None.
    pub fn cpu_percent_since(&self, earlier: &Self) -> Option<f64> {
        let ms = self.elapsed_ms.checked_sub(earlier.elapsed_ms)?;
        if ms == 0 {
            return None;
        }
        let user = self.cpu_user_us.checked_sub(earlier.cpu_user_us)?;
        let system = self.cpu_system_us.checked_sub(earlier.cpu_system_us)?;
        Some((user as f64 + system as f64) / (10.0 * ms as f64))
    }

    /// Observed display callbacks per second in the trailing window.
    pub fn display_link_hz(&self) -> Option<f64> {
        (self.frame_window_ms > 0)
            .then(|| self.frame_window_ticks as f64 * 1000.0 / self.frame_window_ms as f64)
    }

    fn valid(&self) -> bool {
        self.sequence != 0
            && self.frame_window_ms == self.elapsed_ms.min(1000)
            && self.frame_window_ticks <= self.frame_ticks.min(256)
            && (self.frame_window_ms != 0 || self.frame_window_ticks == 0)
            && self.main_delay_ms <= self.elapsed_ms
            && self.longest_stall_ms <= self.elapsed_ms
            && self.stalls <= self.elapsed_ms / STALL_MS
            && if self.stalls == 0 {
                self.longest_stall_ms == 0
                    && self.main_delay_ms < STALL_MS
                    && self.main_state != MainState::Stalled
            } else {
                self.longest_stall_ms >= STALL_MS
                    && self.main_delay_ms <= self.longest_stall_ms
                    && self.main_state != MainState::Starting
                    && (self.main_state != MainState::Stalled || self.main_delay_ms >= STALL_MS)
            }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DiagnosticSource {
    Agent,
    App,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DiagnosticEvent {
    Installed,
    MainReady,
    BecameActive,
    EnteredBackground,
    MemoryWarning,
    MainStalled,
    MainRecovered,
    Ready,
    Action,
    NetworkStarted,
    NetworkCompleted,
    NetworkRetry,
    NetworkFailed,
    StorageRead,
    StorageWrite,
    ValidationFailed,
    RenderCompleted,
    OperationCancelled,
    Failure,
}

impl DiagnosticEvent {
    /// Fixed, human-readable messages. Clients can localize the event codes.
    pub fn message(self) -> &'static str {
        match self {
            Self::Installed => "Diagnostics started",
            Self::MainReady => "Main queue answered its first probe",
            Self::BecameActive => "App became active",
            Self::EnteredBackground => "App entered the background",
            Self::MemoryWarning => "App received a memory warning",
            Self::MainStalled => "Main queue probe exceeded its time limit",
            Self::MainRecovered => "Main queue answered after a stall",
            Self::Ready => "App ready",
            Self::Action => "Action performed",
            Self::NetworkStarted => "Request started",
            Self::NetworkCompleted => "Request completed",
            Self::NetworkRetry => "Retrying request",
            Self::NetworkFailed => "Request failed",
            Self::StorageRead => "Read from storage",
            Self::StorageWrite => "Wrote to storage",
            Self::ValidationFailed => "Validation failed",
            Self::RenderCompleted => "Rendering completed",
            Self::OperationCancelled => "Operation cancelled",
            Self::Failure => "Operation failed",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DiagnosticEntry {
    pub id: u64,
    pub elapsed_ms: u64,
    pub source: DiagnosticSource,
    pub level: ConsoleLevel,
    pub event: DiagnosticEvent,
}

impl DiagnosticEntry {
    fn valid(self, minimum: ConsoleLevel) -> bool {
        use DiagnosticEvent::*;
        self.level >= minimum
            && match self.event {
                MemoryWarning | MainStalled => {
                    self.source == DiagnosticSource::Agent && self.level == ConsoleLevel::Warning
                }
                Installed | MainReady | BecameActive | EnteredBackground | MainRecovered => {
                    self.source == DiagnosticSource::Agent && self.level == ConsoleLevel::Info
                }
                _ => self.source == DiagnosticSource::App,
            }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DiagnosticPage {
    pub sequence: u64,
    pub partial: bool,
    pub level: ConsoleLevel,
    pub oldest: u64,
    pub newest: u64,
    /// Exclusive cursor. Advances past filtered entries when the snapshot
    /// contains no further matches. Reset when changing generation or filter.
    pub next: u64,
    pub more: bool,
    pub overwritten: u64,
    pub expired: u64,
    pub entries: Vec<DiagnosticEntry>,
}

impl DiagnosticPage {
    fn valid(&self, query: Option<Query>) -> bool {
        let Some(lost) = self.expired.checked_add(self.overwritten) else {
            return false;
        };
        let Some(retained) = self.newest.checked_sub(lost) else {
            return false;
        };
        let oldest = if retained == 0 { 0 } else { lost + 1 };
        if self.sequence == 0
            || !self.partial
            || self.oldest != oldest
            || retained > CAPACITY
            || self.entries.len() as u64 > retained
            || self.entries.iter().any(|entry| {
                entry.id < oldest || entry.id > self.newest || !entry.valid(self.level)
            })
            || self
                .entries
                .windows(2)
                .any(|pair| pair[1].id <= pair[0].id || pair[1].elapsed_ms < pair[0].elapsed_ms)
        {
            return false;
        }
        if let (Some(first), Some(last)) = (self.entries.first(), self.entries.last()) {
            if last.elapsed_ms - first.elapsed_ms >= RETENTION_MS {
                return false;
            }
            if self.more {
                if self.next != last.id || self.next >= self.newest {
                    return false;
                }
            } else if self.next != self.newest {
                return false;
            }
        } else if self.more || self.next < self.newest {
            return false;
        }
        if let Some(query) = query {
            if self.level != query.level
                || self.entries.len() as u64 > query.limit
                || self
                    .entries
                    .first()
                    .is_some_and(|entry| entry.id <= query.after)
                || (self.more && self.entries.len() as u64 != query.limit)
                || (!self.more && self.next != self.newest.max(query.after))
            {
                return false;
            }
            // Debug includes every retained record. Gaps in that projection
            // would silently discard events at a client's next read.
            if query.level == ConsoleLevel::Debug {
                let available = self.newest.saturating_sub(query.after.max(lost));
                if self.entries.len() as u64 != available.min(query.limit)
                    || self.more != (available > query.limit)
                    || self
                        .entries
                        .iter()
                        .enumerate()
                        .any(|(i, entry)| entry.id != self.newest - available + i as u64 + 1)
                {
                    return false;
                }
            }
        }
        true
    }
}

struct Query {
    after: u64,
    limit: u64,
    level: ConsoleLevel,
}

fn query(cmd: &str, args: &Value) -> wire::Result<Option<Query>> {
    let fields = args.as_object().ok_or(INVALID)?;
    if cmd == "diagnostics" && fields.is_empty() {
        return Ok(None);
    }
    if cmd != "diagnostic_logs"
        || fields
            .keys()
            .any(|field| !matches!(field.as_str(), "after" | "limit" | "level"))
    {
        return Err(INVALID);
    }
    let number = |key: &str, default: u64| {
        fields
            .get(key)
            .map_or(Ok(default), |v| v.as_u64().ok_or(INVALID))
    };
    let after = number("after", 0)?;
    let limit = number("limit", PAGE_SIZE)?;
    if !(1..=PAGE_SIZE).contains(&limit) {
        return Err(INVALID);
    }
    let level = fields.get("level").map_or(Ok(ConsoleLevel::Debug), |v| {
        ConsoleLevel::deserialize(v).map_err(|_| INVALID)
    })?;
    Ok(Some(Query {
        after,
        limit,
        level,
    }))
}

#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    query(cmd, args).map(|_| ())
}

// A unit enum can normally deserialize from {"variant":null}, and structs
// from arrays. Require the exact JSON shape before forwarding any reply.
fn strict<T: DeserializeOwned + Serialize>(reply: &Value) -> wire::Result<T> {
    let typed = T::deserialize(reply).map_err(|_| MALFORMED)?;
    if &serde_json::to_value(&typed).map_err(|_| MALFORMED)? != reply {
        return Err(MALFORMED);
    }
    Ok(typed)
}

fn check(cmd: &str, reply: &Value, query: Option<Query>) -> wire::Result<()> {
    let valid = match cmd {
        "diagnostics" => strict::<Diagnostics>(reply)?.valid(),
        "diagnostic_logs" => {
            let entries = reply["entries"].as_array().ok_or(MALFORMED)?;
            entries.len() <= PAGE_SIZE as usize && strict::<DiagnosticPage>(reply)?.valid(query)
        }
        _ => return Err(INVALID),
    };
    valid.then_some(()).ok_or(MALFORMED)
}

#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    check(cmd, reply, None)
}

#[doc(hidden)]
pub fn checked_for(cmd: &str, args: &Value, reply: &Value) -> wire::Result<()> {
    check(cmd, reply, query(cmd, args)?)
}

impl Control {
    /// Read an opted-in generation without posting work to the main queue.
    pub fn diagnostics(&mut self) -> Result<Diagnostics> {
        decode(self.call("diagnostics", "", json!({}))?)
    }

    /// Read a non-consuming page at or above the requested severity.
    pub fn diagnostic_logs(
        &mut self,
        after: u64,
        limit: u8,
        level: ConsoleLevel,
    ) -> Result<DiagnosticPage> {
        decode(self.call(
            "diagnostic_logs",
            "",
            json!({"after":after, "limit":limit, "level":level}),
        )?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LOGS: &str = "diagnostic_logs";

    fn sample() -> Value {
        json!({
            "sequence": 7, "elapsed_ms": 1600, "cpu_user_us": 50000, "cpu_system_us": 15000,
            "resident_bytes": 1_000_000, "footprint_bytes": 750_000,
            "frame_source": "display_link", "frame_ticks": 96, "frame_window_ms": 1000,
            "frame_window_ticks": 60, "main_state": "responsive", "main_delay_ms": 3,
            "stalls": 0, "longest_stall_ms": 0
        })
    }

    fn page() -> Value {
        json!({
            "sequence": 3, "level": "warning", "partial": true,
            "oldest": 6, "newest": 9, "overwritten": 2, "expired": 3,
            "next": 8, "more": true,
            "entries": [
                {"id": 6, "elapsed_ms": 11, "level": "warning", "source": "agent", "event": "main_stalled"},
                {"id": 8, "elapsed_ms": 16, "level": "error", "source": "app", "event": "network_failed"}
            ]
        })
    }

    #[test]
    fn queries_have_no_raw_mode_or_implicit_coercions() {
        for cmd in ["diagnostics", LOGS] {
            assert!(validate(cmd, &json!({})).is_ok());
            for bad in [json!(null), json!([]), json!({"raw":true})] {
                assert_eq!(validate(cmd, &bad), Err(INVALID));
            }
        }
        assert_eq!(validate("diagnostics", &json!({"after":0})), Err(INVALID));
        for bad in [
            json!({"after":-1}),
            json!({"after":1.0}),
            json!({"after":true}),
            json!({"after":"0"}),
            json!({"limit":null}),
            json!({"limit":0}),
            json!({"limit":65}),
            json!({"level":null}),
            json!({"level":"WARN"}),
            json!({"level":{"info":null}}),
        ] {
            assert_eq!(validate(LOGS, &bad), Err(INVALID));
        }
        for level in ["debug", "info", "warning", "error", "fault"] {
            assert!(validate(LOGS, &json!({"level":level, "after":u64::MAX,"limit":64})).is_ok());
        }
    }

    #[test]
    fn sample_invariants_and_derived_rates() {
        let initial: Diagnostics = strict(&sample()).unwrap();
        assert!(initial.valid());
        assert_eq!(initial.display_link_hz(), Some(60.0));
        assert_eq!(initial.cpu_percent_since(&initial), None);
        let mut later = initial;
        later.elapsed_ms += 1000;
        later.cpu_user_us += 1_500_000;
        later.cpu_system_us += 500_000;
        assert_eq!(later.cpu_percent_since(&initial), Some(200.0));
        assert_eq!(initial.cpu_percent_since(&later), None);
        later.cpu_user_us = 0;
        assert_eq!(later.cpu_percent_since(&initial), None);
        later.frame_window_ms = 0;
        assert_eq!(later.display_link_hz(), None);
        for (key, value) in [
            ("sequence", json!(0)),
            ("footprint_bytes", json!(-1)),
            ("cpu_user_us", json!(1.5)),
            ("frame_window_ms", json!(999)),
            ("frame_window_ticks", json!(97)),
            ("frame_source", json!("rendered")),
            ("main_state", json!({"responsive":null})),
            ("main_state", json!("stalled")),
            ("main_delay_ms", json!(500)),
            ("stalls", json!(1)),
            ("longest_stall_ms", json!(1)),
            ("reason", json!("private")),
        ] {
            let mut bad = sample();
            bad[key] = value;
            assert_eq!(checked("diagnostics", &bad), Err(MALFORMED), "{key}");
        }
        let mut delayed = sample();
        delayed["main_delay_ms"] = json!(550);
        delayed["stalls"] = json!(1);
        delayed["longest_stall_ms"] = json!(550);
        delayed["main_state"] = json!("stalled");
        assert!(checked_for("diagnostics", &json!({}), &delayed).is_ok());
        // A completed probe can carry a high latency until the next tick.
        delayed["main_state"] = json!("responsive");
        assert!(checked("diagnostics", &delayed).is_ok());
        delayed["stalls"] = json!(4);
        assert_eq!(checked("diagnostics", &delayed), Err(MALFORMED));
    }

    #[test]
    fn closed_reply_schema_and_agent_provenance() {
        assert!(checked(LOGS, &page()).is_ok());
        for (key, value) in [
            ("sequence", json!(0)),
            ("level", json!("error")),
            ("partial", json!(false)),
            ("oldest", json!(5)),
            ("newest", json!(262)),
            ("next", json!(9)),
            ("expired", json!(u64::MAX)),
            ("entries", json!([])),
            ("raw", json!("private")),
            ("entries", json!(vec![page()["entries"][0].clone(); 65])),
        ] {
            let mut bad = page();
            bad[key] = value;
            assert_eq!(checked(LOGS, &bad), Err(MALFORMED), "{key}");
        }
        for (key, value) in [
            ("id", json!(6)),
            ("id", json!(10)),
            ("elapsed_ms", json!(10)),
            ("elapsed_ms", json!(60_011)),
            ("event", json!("private")),
            ("event", json!("main_ready")),
            ("event", json!({"action":null})),
            ("source", json!("agent")),
            ("source", json!({"app":null})),
            ("level", json!("info")),
            ("message", json!("private")),
        ] {
            let mut bad = page();
            bad["entries"][1][key] = value;
            assert_eq!(checked(LOGS, &bad), Err(MALFORMED), "{key}");
        }
    }

    #[test]
    fn filtered_cursor_can_advance_past_non_matching_events() {
        let args = json!({"level":"warning","after":4,"limit":2});
        assert!(checked_for(LOGS, &args, &page()).is_ok());
        for wrong in [
            json!({"level":"warning","after":6,"limit":2}),
            json!({"level":"warning","limit":1}),
            json!({"level":"warning","limit":3}),
            json!({"limit":2}),
            json!({"limit":2,"level":"info"}),
        ] {
            assert_eq!(checked_for(LOGS, &wrong, &page()), Err(MALFORMED));
        }
        let mut tail = page();
        tail["more"] = json!(false);
        tail["next"] = json!(9);
        assert!(checked_for(LOGS, &args, &tail).is_ok());
        tail["entries"] = json!([]);
        assert!(checked_for(LOGS, &args, &tail).is_ok());
        tail["next"] = json!(u64::MAX);
        assert_eq!(checked_for(LOGS, &args, &tail), Err(MALFORMED));
        let future = json!({"after":u64::MAX,"level":"warning"});
        assert!(checked_for(LOGS, &future, &tail).is_ok());
    }

    #[test]
    fn unfiltered_pages_cannot_hide_losses_or_skip_ids() {
        let args = json!({"limit":2});
        let mut result = page();
        result["level"] = json!("debug");
        assert_eq!(checked_for(LOGS, &args, &result), Err(MALFORMED));
        result["entries"][1]["id"] = json!(7);
        result["next"] = json!(7);
        assert!(checked_for(LOGS, &args, &result).is_ok());
        result["entries"] = json!([]);
        result["next"] = json!(9);
        result["more"] = json!(false);
        assert_eq!(checked_for(LOGS, &args, &result), Err(MALFORMED));
        result["expired"] = json!(7);
        result["oldest"] = json!(0);
        assert!(checked_for(LOGS, &args, &result).is_ok());
    }
}
