# Inspect URLSession traffic

Use a trusted test app and a local server that returns synthetic responses. The server should bind only to loopback, serve only test data and never forward requests. The offline rule restricts the app process. A separate server has its own network permissions.

The default `traffic` command remains available for cumulative task counts. It keeps no flow history. Two independent launch options enable per-request inspection and a local HTTP proxy.

| Launch field | CLI option | Effect |
| --- | --- | --- |
| `capture_network: true` | `--capture-network` | Keep a short in-memory history of eligible HTTP data tasks. |
| `loopback_proxy: true` | `--loopback-proxy` | Route explicitly marked foreground test sessions through the selected local HTTP proxy. |

Capture works on a connected generation without a port. The proxy requires `offline: true` and one `loopback_port` from 1 through 65535. The CLI equivalents are `--offline --allow-loopback PORT`. Choose a port your test already owns. Request the tools again on relaunch. A proxy session cannot share its listener with a development server configured through `metro_port`. Neither option changes system proxy settings, certificates, trust decisions or pinning.

## Read completed tasks

Follow the [client protocol](protocol.md) to launch and connect. Check control v2 `hello` for `capture_network: true`, `fidelity.network_flows: "partial"` and both commands. The owner and drivers can read. Observers cannot. Send no ticket or geometry revision. Each read runs on the control worker and leaves the history intact.

Send `network_flows` with `{"after":0,"limit":16}`. Both fields are optional. The default cursor is zero and the default page size is 16. The limit can be 1 through 16. A response might look like this.

```json
{
  "sequence": 9,
  "partial": true,
  "oldest": 1,
  "next": 1,
  "more": false,
  "overwritten": 0,
  "expired": 0,
  "entries": [
    {
      "id": 1,
      "elapsed_ms": 402,
      "duration_ms": 15,
      "method": "POST",
      "status": 200,
      "failed": false,
      "request_bytes": 19,
      "response_bytes": 20
    }
  ]
}
```

* Use `next` as the next exclusive cursor. An empty page echoes the requested cursor. Read again while `more` is true.
* IDs follow completion order. The last 64 completions are readable for up to 60 seconds. `oldest` is zero when the history is empty. `overwritten` and `expired` count evictions by capacity and age. Discard all IDs and cursors on a generation change.
* `elapsed_ms` measures time from capture installation to completion. `duration_ms` starts at first observed resume. Both use a monotonic clock. Byte counts reflect the observed task or in-memory payload and can differ from on-the-wire sizes.
* Methods are limited to `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` and `OTHER`. A status of zero means no HTTP status was available. An HTTP error response can have `failed: false`. That flag identifies transport errors.

Send `network_flow` with `{"id":1}` for one detail. The response includes `sequence`, `partial: true` and `flow`. An unknown, expired or evicted ID gives `flow: null`. Otherwise `flow.summary` has the same shape as a list entry. Each of `flow.request` and `flow.response` has this shape.

```json
{
  "headers": {
    "content_type": "application/json",
    "content_encoding": "identity"
  },
  "preview": { "state": "approved" }
}
```

The Rust SDK provides `Control::network_flows(after, limit)` and `Control::network_flow(id)`. Their result types are `appsim::network_flows::NetworkFlowPage` and `appsim::network_flows::NetworkFlowDetail`.

## Read private HTTP details

Check `hello.fidelity.network_capture`. If present, a retained detail also has `flow.http`. Its `method` preserves the original method (up to 64 bytes), `url` includes the query (up to 8192 characters), `url_truncated` indicates clipping and `error_code` is the numeric Foundation error or zero. Use the summary for status, failure, counts and timing. Start time relative to capture is approximately `elapsed_ms - duration_ms`.

Each of `flow.http.request` and `flow.http.response` carries a `headers` dictionary, `headers_truncated`, `body_base64` and `body_truncated`. Each side keeps up to 128 headers totaling 16384 UTF-8 bytes and the first 65536 body bytes. Null means unavailable. An empty string represents zero bytes. Both public URLSession data-task completion APIs supply response bytes. Delegate-only transfers may have metadata alone. The inspector never drains a request stream. Foundation can consolidate headers, add transport fields or decode content. The original request and final response describe one task, including redirects.

URLs, headers and bodies can contain credentials. Use synthetic data. Capture keeps these details in the generation's private memory and sends them only to a controller on explicit lookup. They stay out of logs, history receipts, summaries and SDK debug output. Handle the reply as sensitive.

## Opt in to a synthetic preview

The legacy preview below is independent of the private HTTP fields. Content type is normalized to `application/json`, `text/plain`, `application/octet-stream`, `none` or `other`. Content encoding is `identity`, `gzip`, `br` or `other`.

A preview defaults to `null`. To enable one, the operator must first enable capture. The test app must then use a request-based data task with a completion handler and explicitly mark that request.

```swift
request.setValue("fixture-v1", forHTTPHeaderField: "X-Appsim-Preview")
request.setValue("application/json", forHTTPHeaderField: "Content-Type")
request.httpBody = Data(#"{"state":"pending"}"#.utf8)
```

For a response preview, the local server must also return `X-Appsim-Preview: fixture-v1` and `Content-Type: application/json`. The inspector projects each eligible uncompressed UTF-8 JSON object of at most 512 bytes to one field. Only `state` values `ready`, `pending`, `approved`, `declined`, `expired`, `ok` and `error` can appear. Other fields are discarded. Oversized, malformed and binary bodies have no preview. Explicit authorization, proxy authorization, cookie or API-key headers on the request suppress previews. Responses carrying a cookie-setting or authentication challenge header have no response preview. Use synthetic, credential-free sessions even with these checks.

## Use a local HTTP proxy

Enable `loopback_proxy` at launch and confirm `hello.loopback_proxy` and `fidelity.loopback_proxy: "fixture_http"`. The test app must mark a dedicated session configuration before creating its session.

```swift
let configuration = URLSessionConfiguration.ephemeral
configuration.httpAdditionalHeaders = ["X-Appsim-Proxy": "fixture-v1"]
let session = URLSession(configuration: configuration)
```

The adapter copies the configuration, removes the marker, disables ambient cookies and credential storage on that copy, and configures a plain HTTP proxy at `127.0.0.1` on the selected port. Only marked sessions created through the two foreground URLSession configuration factories participate. Keep credentials and real user data out of these sessions. The local proxy receives the HTTP request itself, including its absolute URL and any headers or body supplied by the app. The inspector's projection does not redact data on the proxy connection.

The system can bypass the proxy for literal loopback destinations. The fixture uses a numeric documentation address in the absolute request URI and a local stub that terminates the request without forwarding. It starts that task only after verifying the effective proxy configuration. Proxying alone never enables capture. Even with both options enabled, a non-loopback origin stays outside flow history.

## Coverage and verification

Connected capture observes HTTP and HTTPS data tasks. With a selected port the original HTTP URL must explicitly name `127.0.0.1`, `localhost` or `[::1]` and the selected port. A final response outside that scope is omitted. URL-only and delegate tasks can report metadata without a preview. Subclasses bypassing the observed methods, background transfers, streams, uploads, downloads, raw sockets and WebKit's separate network process are outside the coverage guarantee. A missing entry cannot prove that a request never happened.

Build the fixture with `bash fixtures/NetworkFlows/build.sh`. Run `python3 -B tests/network_flows.py` against a built engine. The test reserves a temporary loopback port, injects it into a copy of the fixture and checks admission, connected GET and POST, HTTP errors, connection refusal, body truncation, opt-out, role restrictions, projection, pagination, eviction, generation isolation and proxy delivery.
