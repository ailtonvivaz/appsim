//! Owner-only inspection of a verified app home. No app-controlled path is
//! handed to SQLite or opened relative to the host working directory.
use crate::{
    host,
    registry::{FileId, Instance},
    storage,
};
use appsim::{
    data_client::{self, DataKind, DataSource, SourceList},
    wire::{Error, Request, Result},
};
use rusqlite::{Connection, OpenFlags, limits::Limit, types::ValueRef};
use rustix::fs::{self as at, AtFlags, FileType, Mode, OFlags};
use serde_json::{Value, json};
use std::{
    fs::{File, Metadata, Permissions},
    io::{self, Cursor, Read, Seek, SeekFrom},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
    time::{Duration, Instant},
};

const UNSAFE: Error = Error("unsafe_storage");
const MISSING: Error = Error("not_found");
const BUSY: Error = Error("busy");
const UNSUPPORTED: Error = Error("unsupported");
const LARGE: Error = Error("oversize");
const REDACTED: &str = "[redacted]";
const FILE_BYTES: u64 = 128 * 1024;
const DB_BYTES: u64 = 32 * 1024 * 1024;
const RESULT_BYTES: usize = 1024 * 1024;

pub fn read(req: &Request, run: &Instance, root: &Path) -> Result<Value> {
    data_client::validate(&req.cmd, &req.args)?;
    let base = storage::open_dir(&run.verify_data(root)?)?;
    let metadata = base.metadata()?;
    if Some(FileId::from_metadata(&metadata)?) != run.storage_id {
        return Err(UNSAFE);
    }
    let device = metadata.dev();
    let home = Entry::open(&base, "home", device)?;
    if Some(FileId::from_metadata(&home.meta)?) != run.home_id {
        return Err(UNSAFE);
    }
    let home = Home {
        dir: home.file,
        device,
        preferences: format!("Library/Preferences/{}.plist", run.prepared_bundle_id()),
    };
    let reply = match req.cmd.as_str() {
        "data_sources" => json!(home.list()),
        _ => {
            let source = req.arg("source")?;
            let kind = home.kind(source).ok_or(UNSUPPORTED)?;
            let file = home.open(source)?.regular()?;
            let bytes = file.meta.len();
            if kind == DataKind::Sqlite {
                home.database(req, source, file, root)?
            } else {
                if req.cmd == "data_table" {
                    return Err(UNSUPPORTED);
                }
                let mut data = Vec::new();
                file.copy(&mut data, FILE_BYTES)?;
                home.check(source, &file.meta)?;
                let text = text(kind, &data)?;
                json!({"source":source,"kind":kind,"bytes":bytes,"text":text})
            }
        }
    };
    if serde_json::to_vec(&reply)?.len() > RESULT_BYTES {
        return Err(LARGE);
    }
    run.verify_data(root)?;
    Ok(reply)
}

struct Entry {
    file: File,
    meta: Metadata,
}

impl Entry {
    fn open(parent: &File, name: &str, device: u64) -> Result<Self> {
        let stat = at::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|e| {
            if e == rustix::io::Errno::NOENT {
                MISSING
            } else {
                UNSAFE
            }
        })?;
        let mut flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK;
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory => flags |= OFlags::DIRECTORY,
            FileType::RegularFile if stat.st_nlink == 1 => {}
            _ => return Err(UNSAFE),
        }
        let file = File::from(at::openat(parent, name, flags, Mode::empty()).map_err(|_| UNSAFE)?);
        let meta = file.metadata()?;
        if meta.dev() != device
            || meta.ino() != stat.st_ino
            || meta.uid() != host::uid()
            || !(meta.is_dir() || (meta.is_file() && meta.nlink() == 1))
        {
            return Err(UNSAFE);
        }
        Ok(Self { file, meta })
    }

    fn regular(self) -> Result<Self> {
        if !self.meta.is_file() {
            return Err(UNSAFE);
        }
        Ok(self)
    }

    fn copy(&self, out: &mut impl io::Write, max: u64) -> Result<()> {
        if self.meta.len() > max {
            return Err(LARGE);
        }
        if io::copy(&mut (&self.file).take(max + 1), out)? != self.meta.len() {
            return Err(BUSY);
        }
        Ok(())
    }
}

struct Home {
    dir: File,
    device: u64,
    preferences: String,
}

impl Home {
    // Only validated app-relative identifiers and engine-generated suffixes.
    fn open(&self, path: &str) -> Result<Entry> {
        let mut parent = None;
        for name in path.split('/') {
            if name.is_empty() || name.starts_with('.') {
                return Err(UNSAFE);
            }
            let dir = parent.as_ref().map_or(&self.dir, |e: &Entry| &e.file);
            parent = Some(Entry::open(dir, name, self.device)?);
        }
        parent.ok_or(UNSAFE)
    }

    fn check(&self, path: &str, before: &Metadata) -> Result<()> {
        let after = self.open(path).map_err(|_| BUSY)?.regular()?.meta;
        if before.ino() != after.ino()
            || before.len() != after.len()
            || before.mtime() != after.mtime()
            || before.mtime_nsec() != after.mtime_nsec()
            || before.ctime() != after.ctime()
            || before.ctime_nsec() != after.ctime_nsec()
        {
            return Err(BUSY);
        }
        Ok(())
    }

    fn kind(&self, path: &str) -> Option<DataKind> {
        if path == self.preferences {
            return Some(DataKind::Plist);
        }
        if !(path.starts_with("Documents/") || path.starts_with("Library/Application Support/"))
            || path.split('/').any(sensitive)
        {
            return None;
        }
        match path.rsplit_once('.')?.1.to_ascii_lowercase().as_str() {
            "txt" | "md" | "csv" => Some(DataKind::Text),
            "json" => Some(DataKind::Json),
            "plist" => Some(DataKind::Plist),
            "sqlite" | "sqlite3" | "db" => Some(DataKind::Sqlite),
            _ => None,
        }
    }

    fn list(&self) -> SourceList {
        let mut list = SourceList {
            sources: Vec::new(),
            partial: false,
        };
        let mut budget = 1024;
        if let Ok(entry) = self.open(&self.preferences).and_then(Entry::regular) {
            list.sources.push(DataSource {
                source: self.preferences.clone(),
                kind: DataKind::Plist,
                bytes: entry.meta.len(),
            });
        }
        for path in ["Documents", "Library/Application Support"] {
            match self.open(path) {
                Ok(entry) => self.scan(&entry.file, path, &mut budget, &mut list),
                Err(MISSING) => {}
                Err(_) => list.partial = true,
            }
        }
        list.sources.sort_by(|a, b| a.source.cmp(&b.source));
        list
    }

    fn scan(&self, dir: &File, base: &str, budget: &mut usize, list: &mut SourceList) {
        let Ok(entries) = at::Dir::read_from(dir) else {
            list.partial = true;
            return;
        };
        for entry in entries {
            if *budget == 0 || list.sources.len() == 128 {
                list.partial = true;
                return;
            }
            *budget -= 1;
            let Ok(entry) = entry else {
                list.partial = true;
                return;
            };
            let Ok(name) = entry.file_name().to_str() else {
                continue;
            };
            if name.starts_with('.') || sensitive(name) {
                continue;
            }
            let path = format!("{base}/{name}");
            if data_client::validate("data_content", &json!({"source":path})).is_err() {
                list.partial = true;
                continue;
            }
            let Ok(child) = Entry::open(dir, name, self.device) else {
                list.partial = true;
                continue;
            };
            if child.meta.is_dir() {
                self.scan(&child.file, &path, budget, list);
            } else if let Some(kind) = self.kind(&path) {
                list.sources.push(DataSource {
                    source: path,
                    kind,
                    bytes: child.meta.len(),
                });
            }
        }
    }
}

fn sensitive(name: &str) -> bool {
    if name
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|part| {
            ["pin", "auth", "cvv", "cvc", "otp", "pwd"]
                .iter()
                .any(|word| part.eq_ignore_ascii_case(word))
        })
    {
        return true;
    }
    let key = name
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .collect::<String>()
        .to_ascii_lowercase();
    [
        "password",
        "passwd",
        "passcode",
        "passphrase",
        "secret",
        "token",
        "credential",
        "keychain",
        "cookie",
        "authorization",
        "authentication",
        "oauth",
        "apikey",
        "privatekey",
        "securestore",
        "signingkey",
        "session",
        "bearer",
        "websitedata",
        "webkit",
        "creditcard",
        "cardnumber",
        "securitycode",
    ]
    .iter()
    .any(|term| key.contains(term))
}

// Key/value stores often put a credential's name in a row, not a column.
fn named_secret(name: &str, value: &Value) -> bool {
    (name.eq_ignore_ascii_case("key") || name.eq_ignore_ascii_case("name"))
        && value.as_str().is_some_and(sensitive)
}

fn redact(v: &mut Value) {
    match v {
        Value::Array(values) => values.iter_mut().for_each(redact),
        Value::Object(entries) => {
            let hidden = entries.iter().any(|(k, v)| named_secret(k, v));
            for (key, child) in entries {
                if hidden || sensitive(key) {
                    *child = json!(REDACTED);
                } else {
                    redact(child);
                }
            }
        }
        Value::String(s) if sensitive(s) => *v = json!(REDACTED),
        _ => {}
    }
}

// A small binary plist can refer to the same collection many times. Bound
// cumulative input, including repeated reads after a seek.
struct PlistInput<'a> {
    cursor: Cursor<&'a [u8]>,
    left: usize,
}

impl Read for PlistInput<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.left == 0 {
            return Err(io::Error::other("plist read limit"));
        }
        let size = buf.len().min(self.left);
        let n = self.cursor.read(&mut buf[..size])?;
        self.left -= n;
        Ok(n)
    }
}

impl Seek for PlistInput<'_> {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        self.cursor.seek(pos)
    }
}

fn plist_value(value: plist::Value) -> Result<Value> {
    use plist::Value as P;
    match value {
        P::Data(bytes) => Ok(json!({"bytes":bytes.len()})),
        P::Array(items) => Ok(Value::Array(
            items.into_iter().map(plist_value).collect::<Result<_>>()?,
        )),
        P::Dictionary(dict) => {
            let mut obj = serde_json::Map::new();
            for (k, v) in dict {
                obj.insert(k, plist_value(v)?);
            }
            Ok(Value::Object(obj))
        }
        value => serde_json::to_value(value).map_err(|_| UNSUPPORTED),
    }
}

fn text(kind: DataKind, data: &[u8]) -> Result<String> {
    let mut value = match kind {
        DataKind::Json => serde_json::from_slice(data).map_err(|_| UNSUPPORTED)?,
        DataKind::Plist => {
            let input = PlistInput {
                cursor: Cursor::new(data),
                left: 512 * 1024,
            };
            plist_value(plist::Value::from_reader(input).map_err(|_| UNSUPPORTED)?)?
        }
        DataKind::Text => {
            let raw = std::str::from_utf8(data).map_err(|_| UNSUPPORTED)?;
            if raw.contains('\0') || sensitive(raw) {
                return Err(UNSUPPORTED);
            }
            return Ok(raw.to_owned());
        }
        DataKind::Sqlite => return Err(UNSUPPORTED),
    };
    redact(&mut value);
    serde_json::to_string(&value).map_err(|_| UNSUPPORTED)
}

impl Home {
    fn optional_file(&self, path: &str) -> Result<Option<Entry>> {
        match self.open(path) {
            Ok(entry) => entry.regular().map(Some),
            Err(MISSING) => Ok(None),
            Err(error) => Err(error),
        }
    }

    fn no_journal(&self, source: &str) -> Result<()> {
        if self
            .optional_file(&format!("{source}-journal"))?
            .is_some_and(|f| f.meta.len() != 0)
        {
            return Err(BUSY);
        }
        Ok(())
    }

    // The original directory may contain arbitrary sidecars and links. Only
    // copy verified main/WAL descriptors. SQLite reconstructs its own WAL
    // index in the private directory and sees committed transactions only.
    fn database(&self, req: &Request, source: &str, main: Entry, root: &Path) -> Result<Value> {
        self.no_journal(source)?;
        let wal_path = format!("{source}-wal");
        let wal = self.optional_file(&wal_path)?;
        let scratch = tempfile::Builder::new()
            .prefix(".inspect-")
            .permissions(Permissions::from_mode(0o700))
            .tempdir_in(root)?;
        let path = scratch.path().join("copy.db");
        main.copy(&mut storage::create(&path, false)?, DB_BYTES)?;
        if let Some(wal) = &wal {
            wal.copy(
                &mut storage::create(&scratch.path().join("copy.db-wal"), false)?,
                DB_BYTES,
            )?;
        }
        self.check(source, &main.meta)?;
        if let Some(wal) = wal {
            self.check(&wal_path, &wal.meta)?;
        } else if self.optional_file(&wal_path)?.is_some() {
            return Err(BUSY);
        }
        self.no_journal(source)?;
        let response = query(&path, req, source, main.meta.len());
        scratch.close().map_err(|_| Error("storage_failed"))?;
        response
    }
}

fn sql_error(err: rusqlite::Error) -> Error {
    use rusqlite::ErrorCode::*;
    match err.sqlite_error_code() {
        Some(DatabaseBusy | DatabaseLocked) => BUSY,
        Some(OperationInterrupted) => Error("deadline"),
        Some(TooBig) => LARGE,
        _ => UNSUPPORTED,
    }
}

fn query(path: &Path, req: &Request, source: &str, bytes: u64) -> Result<Value> {
    let mut db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(sql_error)?;
    db.busy_timeout(Duration::ZERO).map_err(sql_error)?;
    for (limit, n) in [
        (Limit::SQLITE_LIMIT_LENGTH, 1024 * 1024),
        (Limit::SQLITE_LIMIT_SQL_LENGTH, 64 * 1024),
        (Limit::SQLITE_LIMIT_COLUMN, 128),
        (Limit::SQLITE_LIMIT_EXPR_DEPTH, 40),
        (Limit::SQLITE_LIMIT_ATTACHED, 0),
        (Limit::SQLITE_LIMIT_VDBE_OP, 50_000),
    ] {
        db.set_limit(limit, n).map_err(sql_error)?;
    }
    let started = Instant::now();
    db.progress_handler(
        1000,
        Some(move || started.elapsed() > Duration::from_millis(500)),
    )
    .map_err(sql_error)?;
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; PRAGMA temp_store=MEMORY;")
        .map_err(sql_error)?;
    let mut tables = Vec::new();
    let mut stmt = db.prepare("PRAGMA main.table_list").map_err(sql_error)?;
    let mut list = stmt.query([]).map_err(sql_error)?;
    while let Some(row) = list.next().map_err(sql_error)? {
        let kind: String = row.get(2).map_err(sql_error)?;
        let name: String = row.get(1).map_err(sql_error)?;
        if kind != "table"
            || name.to_ascii_lowercase().starts_with("sqlite_")
            || sensitive(&name)
            || name.is_empty()
            || name.contains(char::is_control)
            || name.len() > 128
        {
            continue;
        }
        if tables.len() == 128 {
            return Err(LARGE);
        }
        tables.push(name);
    }
    if req.cmd == "data_content" {
        tables.sort_unstable();
        return Ok(json!({"source":source, "kind":"sqlite", "bytes":bytes, "tables":tables}));
    }
    let table = req.arg("table")?;
    if !tables.iter().any(|t| t == table) {
        return Err(MISSING);
    }
    let offset = req.args["offset"].as_u64().unwrap_or(0);
    let limit = req.args["limit"].as_u64().unwrap_or(25);
    // Only a name from this snapshot may be quoted as an identifier.
    let quoted = table.replace('"', "\"\"");
    // Read names as fallible row values. Statement::column_names assumes
    // UTF-8 and can panic on a malformed, app-supplied schema.
    let mut info = db
        .prepare(&format!("PRAGMA main.table_xinfo(\"{quoted}\")"))
        .map_err(sql_error)?;
    let columns = info
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(sql_error)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(sql_error)?;
    let sql = format!("SELECT * FROM main.\"{quoted}\" NOT INDEXED LIMIT ?1 OFFSET ?2");
    let mut stmt = db.prepare(&sql).map_err(sql_error)?;
    if columns.is_empty() || columns.len() != stmt.column_count() {
        return Err(UNSUPPORTED);
    }
    let hidden: Vec<bool> = columns.iter().map(|s| sensitive(s)).collect();
    let mut cursor = stmt.query([limit + 1, offset]).map_err(sql_error)?;
    let mut rows = Vec::new();
    let mut more = false;
    let mut size = 0;
    while let Some(row) = cursor.next().map_err(sql_error)? {
        if rows.len() == limit as usize {
            more = true;
            break;
        }
        let mut values = Vec::new();
        for (i, hidden) in hidden.iter().enumerate() {
            let value = if *hidden {
                json!(REDACTED)
            } else {
                match row.get_ref(i).map_err(sql_error)? {
                    ValueRef::Null => Value::Null,
                    ValueRef::Integer(n) => json!(n),
                    ValueRef::Real(n) => json!(n),
                    ValueRef::Text(s) if s.len() <= 4096 => {
                        let s = std::str::from_utf8(s).map_err(|_| UNSUPPORTED)?;
                        json!(s)
                    }
                    ValueRef::Text(s) | ValueRef::Blob(s) => json!({"bytes":s.len()}),
                }
            };
            values.push(value);
        }
        if columns.iter().zip(&values).any(|(k, v)| named_secret(k, v)) {
            values.fill(json!(REDACTED));
        } else {
            values.iter_mut().for_each(redact);
        }
        size += serde_json::to_vec(&values)?.len();
        if size > RESULT_BYTES {
            return Err(LARGE);
        }
        rows.push(values);
    }
    Ok(
        json!({"source":source,"table":table,"columns":columns,"rows":rows,"offset":offset,"more":more}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn binary_plist_hides_data_and_nested_credentials() {
        let mut account = plist::Dictionary::new();
        account.insert("score".into(), 42.into());
        account.insert("refresh_token".into(), "canary".into());
        account.insert("payload".into(), plist::Value::Data(vec![1, 2, 3]));
        let mut bytes = Vec::new();
        plist::Value::Array(vec![account.into()])
            .to_writer_binary(&mut bytes)
            .unwrap();
        let value: Value = serde_json::from_str(&text(DataKind::Plist, &bytes).unwrap()).unwrap();
        assert_eq!(
            value,
            json!([{"score":42,"refresh_token":REDACTED,"payload":{"bytes":3}}])
        );
        assert_eq!(
            text(DataKind::Text, b"Authorization: Bearer canary"),
            Err(UNSUPPORTED)
        );
        let pairs =
            br#"[{"key":"refresh_token","value":"canary"},{"name":"theme","value":"blue"}]"#;
        let preview = text(DataKind::Json, pairs).unwrap();
        assert!(!preview.contains("canary"));
        assert!(preview.contains("blue"));
        assert!(sensitive("auth.json"));
    }

    #[test]
    fn private_wal_snapshot_reads_only_committed_rows() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let dir = storage::open_dir(root).unwrap();
        let home = Home {
            device: dir.metadata().unwrap().dev(),
            dir,
            preferences: String::new(),
        };
        let source = "items.sqlite";
        let db = Connection::open(root.join(source)).unwrap();
        db.execute_batch(
            "PRAGMA journal_mode=WAL;
             PRAGMA wal_autocheckpoint=0;
             CREATE TABLE items (name TEXT, value BLOB, api_key TEXT);
             INSERT INTO items VALUES ('visible', X'0809','canary'), ('second', NULL, NULL);
             BEGIN IMMEDIATE;
             UPDATE items SET name='uncommitted';",
        )
        .unwrap();
        let request: Request = serde_json::from_value(json!({
            "v":1,"id":"test","auth":"","cmd":"data_table",
            "args":{"source":source,"table":"items","limit":1}
        }))
        .unwrap();
        let inspect = || home.database(&request, source, home.open(source).unwrap(), root);
        let before = fs::read(root.join("items.sqlite-wal")).unwrap();
        let page = inspect().unwrap();
        assert_eq!(page["rows"], json!([["visible",{"bytes":2},REDACTED]]));
        assert_eq!(page["more"], true);
        assert_eq!(before, fs::read(root.join("items.sqlite-wal")).unwrap());
        db.execute_batch("ROLLBACK").unwrap();
        fs::write(root.join("items.sqlite-journal"), [1]).unwrap();
        assert_eq!(inspect(), Err(BUSY));
        assert!(!root.read_dir().unwrap().any(|e| {
            e.unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".inspect-")
        }));
    }
}
