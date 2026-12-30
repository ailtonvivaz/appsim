//! Generation-local, driver-only HTTP diagnostics. Keep private bytes out
//! of summary pages, Debug output and persistent operation receipts.
use base64::{Engine, engine::general_purpose::STANDARD};
use std::collections::BTreeMap;

use crate::{Control, Result, decode, wire};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

const INVALID: wire::Error = wire::Error("invalid_request");
const MALFORMED: wire::Error = wire::Error("invalid_response");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum Method {
    Get,
    Head,
    Post,
    Put,
    Patch,
    Delete,
    Options,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ContentType {
    None,
    #[serde(rename = "application/json")]
    Json,
    #[serde(rename = "text/plain")]
    Text,
    #[serde(rename = "application/octet-stream")]
    Binary,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ContentEncoding {
    Identity,
    Gzip,
    Br,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Headers {
    pub content_type: ContentType,
    pub content_encoding: ContentEncoding,
}

/// A closed vocabulary even when a fixture accidentally sends other fields.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum FixtureState {
    Ready,
    Pending,
    Approved,
    Declined,
    Expired,
    Ok,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct BodyPreview {
    pub state: FixtureState,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct FlowPart {
    pub headers: Headers,
    pub preview: Option<BodyPreview>,
}

impl FlowPart {
    fn valid(self, bytes: u64) -> bool {
        self.preview.is_none()
            || ((1..=512).contains(&bytes)
                && self.headers.content_type == ContentType::Json
                && self.headers.content_encoding == ContentEncoding::Identity)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct NetworkFlowSummary {
    /// Monotonic completion order within one generation.
    pub id: u64,
    /// Completion time relative to installation of this capture.
    pub elapsed_ms: u64,
    /// Time from first observed resume to completion.
    pub duration_ms: u64,
    pub method: Method,
    /// Zero when no HTTP status is available.
    pub status: u16,
    /// Transport failure. An HTTP 4xx or 5xx alone doesn't set this flag.
    pub failed: bool,
    pub request_bytes: u64,
    pub response_bytes: u64,
}

impl NetworkFlowSummary {
    fn valid(self) -> bool {
        self.id != 0
            && self.duration_ms <= self.elapsed_ms
            && (self.status == 0 || (100..=599).contains(&self.status))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct NetworkFlowPage {
    pub sequence: u64,
    pub partial: bool,
    /// Zero when no completed request is still retained.
    pub oldest: u64,
    pub next: u64,
    pub more: bool,
    pub overwritten: u64,
    pub expired: u64,
    pub entries: Vec<NetworkFlowSummary>,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct HttpMessage {
    pub headers: BTreeMap<String, String>,
    pub headers_truncated: bool,
    pub body_base64: Option<String>,
    pub body_truncated: bool,
}

impl HttpMessage {
    fn valid(&self) -> bool {
        self.headers.len() <= 128
            && self
                .headers
                .iter()
                .map(|(k, v)| k.len() + v.len())
                .sum::<usize>()
                <= 16384
            && match &self.body_base64 {
                None => !self.body_truncated,
                Some(data) => {
                    data.len() <= 87384
                        && STANDARD.decode(data).is_ok_and(|bytes| {
                            bytes.len() <= 65536 && (!self.body_truncated || bytes.len() == 65536)
                        })
                }
            }
    }
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct HttpCapture {
    pub method: String,
    pub url: String,
    pub url_truncated: bool,
    pub error_code: i64,
    pub request: HttpMessage,
    pub response: HttpMessage,
}

impl HttpCapture {
    fn valid(&self) -> bool {
        !self.method.is_empty()
            && self.method.len() <= 64
            && self.url.len() <= 8192
            && self.url.split_once("://").is_some_and(|(scheme, _)| {
                scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https")
            })
            && self.request.valid()
            && self.response.valid()
    }
}

impl std::fmt::Debug for HttpCapture {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("HttpCapture(<private>)")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct NetworkFlow {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub http: Option<HttpCapture>,
    pub summary: NetworkFlowSummary,
    pub request: FlowPart,
    pub response: FlowPart,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct NetworkFlowDetail {
    pub sequence: u64,
    pub partial: bool,
    /// Absent for unknown, evicted or expired IDs.
    pub flow: Option<NetworkFlow>,
}

fn flow_id(args: &Value) -> wire::Result<u64> {
    if args.as_object().is_none_or(|fields| fields.len() != 1) {
        return Err(INVALID);
    }
    args["id"].as_u64().filter(|id| *id > 0).ok_or(INVALID)
}

#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    match cmd {
        // Use the same exclusive cursor and 16-item maximum as announcements.
        "network_flows" => wire::announcement_query(args).map(|_| ()),
        "network_flow" => flow_id(args).map(|_| ()),
        _ => Err(INVALID),
    }
}

// Serde also understands sequences for structs and missing Option fields.
// Require a canonical object before returning native data to any raw client.
fn exact<T: DeserializeOwned + Serialize>(reply: &Value) -> wire::Result<T> {
    let value: T = serde_json::from_value(reply.clone()).map_err(|_| MALFORMED)?;
    if serde_json::to_value(&value).map_err(|_| MALFORMED)? != *reply {
        return Err(MALFORMED);
    }
    Ok(value)
}

fn check_page(reply: &Value, after: u64, limit: u8) -> wire::Result<()> {
    wire::capture_entries(reply, after, limit, 16, 64)?;
    let page: NetworkFlowPage = exact(reply)?;
    if page.entries.iter().all(|entry| entry.valid()) {
        Ok(())
    } else {
        Err(MALFORMED)
    }
}

fn check_detail(reply: &Value, id: Option<u64>) -> wire::Result<()> {
    let detail: NetworkFlowDetail = exact(reply)?;
    if detail.sequence == 0 || !detail.partial {
        return Err(MALFORMED);
    }
    if let Some(flow) = detail.flow
        && (!flow.summary.valid()
            || flow.http.as_ref().is_some_and(|http| !http.valid())
            || id.is_some_and(|wanted| wanted != flow.summary.id)
            || !flow.request.valid(flow.summary.request_bytes)
            || !flow.response.valid(flow.summary.response_bytes)
            || (flow.response.preview.is_some()
                && (flow.summary.failed || flow.summary.status == 0)))
    {
        return Err(MALFORMED);
    }
    Ok(())
}

/// Check the projected schema even when the original request is unavailable.
#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    match cmd {
        "network_flows" => {
            let entries = reply["entries"].as_array().ok_or(MALFORMED)?;
            let after = match entries.first() {
                Some(first) => first["id"].as_u64().and_then(|i| i.checked_sub(1)),
                None => reply["next"].as_u64(),
            }
            .ok_or(MALFORMED)?;
            let limit = u8::try_from(entries.len().max(1)).map_err(|_| MALFORMED)?;
            check_page(reply, after, limit)
        }
        "network_flow" => check_detail(reply, None),
        _ => Err(MALFORMED),
    }
}

/// Check both the projection and its correlation to the requested cursor or ID.
#[doc(hidden)]
pub fn checked_for(cmd: &str, args: &Value, reply: &Value) -> wire::Result<()> {
    match cmd {
        "network_flows" => {
            let (after, limit) = wire::announcement_query(args)?;
            check_page(reply, after, limit)
        }
        "network_flow" => check_detail(reply, Some(flow_id(args)?)),
        _ => Err(INVALID),
    }
}

impl Control {
    /// Read up to 16 completed flows after an exclusive cursor. Start at zero.
    /// Discard both the cursor and individual IDs when the generation changes.
    pub fn network_flows(&mut self, after: u64, limit: u8) -> Result<NetworkFlowPage> {
        decode(self.call("network_flows", "", json!({"after":after, "limit":limit}))?)
    }

    /// Look up one detail by completion ID. This never extends retention.
    pub fn network_flow(&mut self, id: u64) -> Result<NetworkFlowDetail> {
        decode(self.call("network_flow", "", json!({"id":id}))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn summary() -> Value {
        json!({"id":6,"elapsed_ms":12,"duration_ms":8,"method":"POST",
               "status":200,"failed":false,"request_bytes":19,"response_bytes":512})
    }

    fn detail() -> Value {
        let headers = json!({"content_type":"application/json","content_encoding":"identity"});
        json!({"sequence":4,"partial":true,"flow":{"summary":summary(),
            "request":{"headers":headers,"preview":{"state":"pending"}},
            "response":{"headers":headers,"preview":{"state":"approved"}}}})
    }

    #[test]
    fn only_bounded_pages_and_exact_positive_ids_are_accepted() {
        assert_eq!(validate("network_flows", &json!({})), Ok(()));
        assert_eq!(validate("network_flow", &json!({"id":u64::MAX})), Ok(()));
        for bad in [
            json!({}),
            json!({"id":0}),
            json!({"id":-1}),
            json!({"id":true}),
            json!({"id":"4"}),
            json!({"id":2.5}),
            json!({"id":1,"raw":true}),
        ] {
            assert_eq!(validate("network_flow", &bad), Err(INVALID));
        }
        for bad in [
            json!({"limit":17}),
            json!({"limit":0}),
            json!({"after":null}),
            json!({"after":-1}),
            json!({"id":1}),
            json!({"url":"hidden"}),
        ] {
            assert_eq!(validate("network_flows", &bad), Err(INVALID));
        }
    }

    #[test]
    fn pages_correlate_cursors_and_reject_unprojected_fields() {
        let args = json!({"after":2,"limit":1});
        let page = json!({"sequence":1,"partial":true,"oldest":6,"next":6,"more":true,
            "overwritten":3,"expired":2,"entries":[summary()]});
        assert_eq!(checked("network_flows", &page), Ok(()));
        assert_eq!(checked_for("network_flows", &args, &page), Ok(()));
        for wrong in [json!({"after":6}), json!({"limit":2})] {
            assert_eq!(checked_for("network_flows", &wrong, &page), Err(MALFORMED));
        }
        for (key, value) in [
            ("url", json!("hidden")),
            ("status", json!(600)),
            ("method", json!("hidden")),
            ("id", json!(0)),
            ("duration_ms", json!(13)),
            ("request_bytes", json!(-1)),
        ] {
            let mut wrong = page.clone();
            wrong["entries"][0][key] = value;
            assert_eq!(checked("network_flows", &wrong), Err(MALFORMED));
        }
    }

    #[test]
    fn details_fail_closed_on_arbitrary_headers_bodies_or_unexpected_ids() {
        let good = detail();
        assert_eq!(checked_for("network_flow", &json!({"id":6}), &good), Ok(()));
        assert_eq!(
            checked_for("network_flow", &json!({"id":7}), &good),
            Err(MALFORMED)
        );
        assert_eq!(
            checked(
                "network_flow",
                &json!({"sequence":5,"partial":true,"flow":null})
            ),
            Ok(())
        );
        for (path, value) in [
            ("/sequence", json!(0)),
            ("/partial", json!(false)),
            ("/flow/summary/response_bytes", json!(513)),
            ("/flow/summary/request_bytes", json!(0)),
            ("/flow/summary/failed", json!(true)),
            ("/flow/summary/status", json!(0)),
            (
                "/flow/request/headers/content_type",
                json!("application/octet-stream"),
            ),
            ("/flow/response/headers/content_encoding", json!("gzip")),
            ("/flow/request/headers", json!({"cookie":"hidden"})),
            (
                "/flow/response/preview",
                json!({"state":"ready","other":"hidden"}),
            ),
            ("/flow/response/preview", json!(["ok"])),
            ("/flow/response/preview/state", json!("hidden")),
        ] {
            let mut bad = good.clone();
            *bad.pointer_mut(path).unwrap() = value;
            assert_eq!(checked("network_flow", &bad), Err(MALFORMED));
        }
        let mut missing = good;
        missing["flow"]["response"]
            .as_object_mut()
            .unwrap()
            .remove("preview");
        assert_eq!(checked("network_flow", &missing), Err(MALFORMED));
    }
}
