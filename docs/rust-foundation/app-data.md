# Inspect app data

An owner can inspect local files, saved preferences and SQLite tables while a trusted test app runs or after it exits with retained storage. Use synthetic test data. File names, table names and values may contain personal information. Keep results out of logs, issue reports and shared captures.

## Enable inspection

Set `offline: true` and `inspect_data: true` on `launch` or `relaunch`. Check `status.inspect_data` for the current generation. Every launch needs a fresh opt-in. A grant to observe, drive or dispose of the app does not grant data access.

Use [management v1](protocol.md) with the owner credential and the exact instance and generation. Omit the ticket for each read. Data inspection works independently of the in-app control stream.

The Rust SDK exposes `Client::data_sources`, `Client::data_content` and `Client::data_table`. The response types live in `appsim::data_client`. Pass the following options to `Client::launch_with_options`.

```rust
let options = appsim::LaunchOptions {
    offline: Some(true),
    tools: appsim::ToolOptions {
        inspect_data: true,
        ..Default::default()
    },
    ..Default::default()
};
```

## Discover and preview files

Send `data_sources` with `{}`. The engine returns a sorted list of app-relative identifiers and sizes in bytes. Reuse an identifier exactly as returned.

```json
{
  "sources": [
    {"source": "Documents/card.json", "kind": "json", "bytes": 72},
    {"source": "Library/Application Support/items.sqlite", "kind": "sqlite", "bytes": 4096}
  ],
  "partial": false
}
```

Discovery covers `Documents`, `Library/Application Support` and the prepared app's own saved preferences plist. The keychain, engine state, caches, other preference domains and host paths are outside this scope. The engine skips hidden entries, links, special files and names that suggest credentials. It verifies each path component relative to its open parent. Identifiers are limited to 12 components and 1,024 UTF-8 bytes.

A scan examines up to 1,024 directory entries and returns at most 128 sources. `partial` signals a scan limit or an inaccessible entry. A file can appear in the list even when its contents exceed the preview limit.

Send `data_content` with `{"source":"Documents/card.json"}`. The response repeats `source`, `kind` and `bytes`. For files up to 128 KiB it includes `text`.

| Kind | File extensions | Preview |
| --- | --- | --- |
| `text` | `.txt`, `.md`, `.csv` | UTF-8 text without embedded NULs |
| `json` | `.json` | JSON text with sensitive values masked |
| `plist` | `.plist` | JSON text converted from the saved plist, with binary data represented by byte counts |
| `sqlite` | `.db`, `.sqlite`, `.sqlite3` | A `tables` array in place of `text` |

Treat previews as untrusted input. Display plain text without evaluating HTML, formulas or links. Structured values under recognizable credential keys are replaced with `"[redacted]"`. The engine skips sensitive file and table names, masks common key/value records and rejects text with recognizable credential markers. These checks are heuristics. Arbitrary app data can still disclose sensitive values. The engine does not decode encrypted stores or return raw database files.

## Page through a table

Use an ordinary table name returned by `data_content`. Views, virtual tables, shadow tables and SQLite internal tables are excluded. Send `data_table` with these arguments.

```json
{"source":"Library/Application Support/items.sqlite","table":"items","offset":0,"limit":2}
```

Rows use the order in `columns`. Blobs and text values over 4,096 bytes yield byte counts.

```json
{
  "source": "Library/Application Support/items.sqlite",
  "table": "items",
  "columns": ["id", "name", "payload", "api_key"],
  "rows": [[1, "red", {"bytes": 3}, "[redacted]"], [2, "green", null, "[redacted]"]],
  "offset": 0,
  "more": true
}
```

The default page starts at offset 0 and requests 25 rows. Use limits from 1 through 50 and offsets from 0 through 100,000. While `more` is true, advance by the number of rows received, staying within the offset limit. Each request takes a new snapshot. Concurrent app changes can move rows across pages. Stop the app and inspect retained storage for a stable multi-page read.

The engine copies the verified main file and any write-ahead log into a private temporary directory. Each file may contain up to 32 MiB. SQLite reads the copy in read-only mode and reconstructs its own index of committed transactions. The engine discards the copy after the request. It never executes client SQL or opens the app's database through SQLite. The inspection limits include 128 visible tables, 128 columns, a query time budget and a 1 MiB response.

## Handle failures

| Error | Client action |
| --- | --- |
| `invalid_request` | Check argument names, path format and integer page bounds. |
| `denied`, `unsupported` | Check the owner credential, opt-in and supported formats. A malformed file or sensitive preview can also return `unsupported`. |
| `stale_generation`, `conflict` | Discard cached identifiers and rediscover sources for the current generation. |
| `not_ready` | Check the instance status. Wait for startup or choose a generation with retained storage. |
| `not_found` | Refresh the source or table list. |
| `busy` | A file changed during inspection or a nonempty rollback journal exists. Let the app finish its write before trying again. |
| `unsafe_storage` | Stop inspection. Verify storage identity and remove links from the test fixture. |
| `oversize`, `deadline` | Try a smaller page or a smaller test data set. |
| `io_failed`, `storage_failed` | Check local storage availability and permissions before retrying. |

## Verify with the sample

The sample saves app preferences and atomically writes a JSON document and a UTF-8 note. Its bundle and executable have different names to exercise Foundation's temporary file handling. It keeps a SQLite write transaction open. The test checks that the committed rows remain readable, the pending update stays invisible and the original write-ahead log remains unchanged. It also exercises privilege checks, generation changes, unsafe paths and size limits.

```sh
bash fixtures/AppData/build.sh
APPSIM_CLI="$PWD/target/debug/appsim" python3 -B tests/app_data.py
```
