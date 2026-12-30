//! Retained, owner-only lifecycle evidence. No app-provided text or samples.
use crate::{Client, ClientError, Result, Status, Target, decode, malformed};
use serde::{Deserialize, Serialize};
use serde_json::json;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TerminationReason {
    Requested,
    OwnerExpired,
    AppExit,
    LaunchTimeout,
    SigningFailed,
    SigningTimeout,
    SupervisorLost,
    ParentLost,
    ChannelLost,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExitAssessment {
    Pending,
    Requested,
    Expired,
    LaunchFailure,
    Normal,
    Nonzero,
    Signaled,
    PossibleCrash,
    Interrupted,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DiagnosticReport {
    pub instance: String,
    pub generation: String,
    pub stage: String,
    pub cleanup: String,
    pub started_ms: u64,
    pub channel_ms: Option<u64>,
    pub interactive_ms: Option<u64>,
    pub last_probe_ms: Option<u64>,
    pub stopping_ms: Option<u64>,
    pub confirmed_ms: Option<u64>,
    pub reason: Option<TerminationReason>,
    pub code: Option<u8>,
    pub signal: Option<u8>,
    /// None when no process exit receipt was available.
    pub forced: Option<bool>,
    pub assessment: ExitAssessment,
}

impl DiagnosticReport {
    fn classify(&self) -> ExitAssessment {
        use ExitAssessment as A;
        use TerminationReason as R;
        if self.stage != "exited" {
            return A::Pending;
        }
        match self.reason {
            Some(R::Requested) => A::Requested,
            Some(R::OwnerExpired) => A::Expired,
            Some(R::SupervisorLost | R::ParentLost | R::ChannelLost) => A::Interrupted,
            _ if self.interactive_ms.is_none() => A::LaunchFailure,
            Some(R::AppExit) if self.forced == Some(false) => match (self.code, self.signal) {
                (Some(0), None) => A::Normal,
                (Some(_), None) => A::Nonzero,
                // Darwin signal numbers, independent of the SDK client's OS.
                // ILL, TRAP, ABRT, FPE, BUS, SEGV and SYS are only evidence.
                (None, Some(4 | 5 | 6 | 8 | 10 | 11 | 12)) => A::PossibleCrash,
                (None, Some(_)) => A::Signaled,
                _ => A::Unknown,
            },
            _ => A::Unknown,
        }
    }

    fn valid(&self, target: &Target) -> bool {
        let receipt = self.code.is_some() ^ self.signal.is_some();
        self.instance == target.instance
            && self.generation == target.generation
            && matches!(
                self.stage.as_str(),
                "reserved" | "preparing" | "starting" | "running" | "stopping" | "exited"
            )
            && matches!(self.cleanup.as_str(), "pending" | "complete" | "blocked")
            && (self.stage == "exited") == self.confirmed_ms.is_some()
            && (self.stage != "exited" || self.cleanup == "complete")
            && !(self.code.is_some() && self.signal.is_some())
            && self.signal != Some(0)
            && self.forced.is_some() == receipt
            && self.assessment == self.classify()
    }

    /// Project a current or archived status into the same bounded summary.
    pub fn from_status(status: &Status) -> Result<Self> {
        if !status.tools.diagnostics {
            return Err(ClientError("unsupported".into()));
        }
        let exit = status.exit.as_ref();
        let number = |key: &str| -> Result<Option<u8>> {
            exit.and_then(|v| v.get(key))
                .filter(|v| !v.is_null())
                .map(|v| {
                    v.as_u64()
                        .and_then(|n| n.try_into().ok())
                        .ok_or_else(malformed)
                })
                .transpose()
        };
        let mut report = Self {
            instance: status.target.instance.clone(),
            generation: status.target.generation.clone(),
            stage: status.stage.clone(),
            cleanup: status.cleanup.clone(),
            started_ms: status.started_ms.ok_or_else(malformed)?,
            channel_ms: status.channel_ms,
            interactive_ms: status.interactive_ms,
            last_probe_ms: status.last_probe_ms,
            stopping_ms: status.stopping_ms,
            confirmed_ms: status.confirmed_ms,
            reason: status.reason.as_ref().map(|reason| {
                serde_json::from_value(json!(reason)).unwrap_or(TerminationReason::Other)
            }),
            code: number("code")?,
            signal: number("signal")?,
            forced: exit
                .map(|v| v["forced"].as_bool().ok_or_else(malformed))
                .transpose()?,
            assessment: ExitAssessment::Pending,
        };
        report.assessment = report.classify();
        if !report.valid(&status.target) {
            return Err(malformed());
        }
        Ok(report)
    }
}

impl Client {
    /// Read the current generation's evidence, including after a confirmed exit.
    pub fn diagnostic_report(&self, target: &Target) -> Result<DiagnosticReport> {
        let report: DiagnosticReport =
            decode(self.manage(Some(target), "diagnostic_report", "", json!({}))?)?;
        if !report.valid(target) {
            return Err(malformed());
        }
        Ok(report)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn report(exit: Value, reason: &str, started: bool) -> DiagnosticReport {
        let state: Status = decode(
            json!({"instance":"1".repeat(32),"generation":"2".repeat(32),
                "build":"a".repeat(64),"stage":"exited","health":"unavailable","cleanup":"complete",
                "reason":reason,"storage":"retained","diagnostics":true,"offline":true,
                "exit":exit,"history":false,"expires_ms":5000,"started_ms":100,
                "interactive_ms":started.then_some(200),"confirmed_ms":600,
                "name":"unauthorized","operation":"confidential"
            }),
        )
        .unwrap();
        DiagnosticReport::from_status(&state).unwrap()
    }

    #[test]
    fn signing_failures_preserve_their_cause_before_launch() {
        for (reason, expected) in [
            ("signing_timeout", TerminationReason::SigningTimeout),
            ("signing_failed", TerminationReason::SigningFailed),
        ] {
            let report = report(Value::Null, reason, false);
            assert_eq!(report.reason, Some(expected));
            assert_eq!(report.assessment, ExitAssessment::LaunchFailure);
        }
    }

    #[test]
    fn exit_evidence_distinguishes_stops_losses_and_possible_faults() {
        use ExitAssessment as A;
        let killed = json!({"signal":9,"forced":false});
        for (exit, why, active, assessment) in [
            (killed.clone(), "app_exit", true, A::Signaled),
            (killed.clone(), "requested", true, A::Requested),
            (killed.clone(), "owner_expired", true, A::Expired),
            (killed, "app_exit", false, A::LaunchFailure),
            (
                json!({"signal":11,"forced":false}),
                "app_exit",
                true,
                A::PossibleCrash,
            ),
            (
                json!({"signal":9,"forced":true}),
                "requested",
                true,
                A::Requested,
            ),
            (
                json!({"signal":9,"forced":true}),
                "app_exit",
                true,
                A::Unknown,
            ),
            (
                json!({"code":0,"forced":false}),
                "app_exit",
                true,
                A::Normal,
            ),
            (
                json!({"code":7,"forced":false}),
                "app_exit",
                true,
                A::Nonzero,
            ),
            (Value::Null, "supervisor_lost", true, A::Interrupted),
            (Value::Null, "untrusted path", true, A::Unknown),
        ] {
            let report = report(exit, why, active);
            assert_eq!(report.assessment, assessment);
            let text = json!(report).to_string();
            for field in ["unauthorized", "confidential", "untrusted path"] {
                assert!(!text.contains(field));
            }
        }
    }

    #[test]
    fn report_rejects_forged_targets_unknown_fields_and_false_crash_claims() {
        let mut report = report(json!({"code":0,"forced":false}), "app_exit", true);
        let target = Target {
            instance: report.instance.clone(),
            generation: report.generation.clone(),
        };
        assert!(report.valid(&target));
        let mut untrusted = json!(report);
        untrusted["stack"] = "untrusted".into();
        assert!(decode::<DiagnosticReport>(untrusted).is_err());
        report.assessment = ExitAssessment::PossibleCrash;
        assert!(!report.valid(&target));
        report.assessment = ExitAssessment::Normal;
        report.signal = Some(11);
        assert!(!report.valid(&target));
        report.signal = None;
        report.generation = "3".repeat(32);
        assert!(!report.valid(&target));
    }
}
