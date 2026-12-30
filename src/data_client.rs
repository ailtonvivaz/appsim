//! Read-only app data for an owner that enabled inspection at launch.
//! Treat all names and values as sensitive, untrusted app output.
use crate::{Client, Result, Target, decode, malformed, wire};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum DataKind {
    Json,
    Plist,
    Text,
    Sqlite,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct DataSource {
    /// Relative identifier supplied by the engine. Pass it back unchanged.
    pub source: String,
    pub kind: DataKind,
    pub bytes: u64,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct SourceList {
    pub sources: Vec<DataSource>,
    /// The scan hit a limit or could not inspect a directory.
    pub partial: bool,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(untagged)]
pub enum DataContent {
    File {
        #[serde(flatten)]
        source: DataSource,
        /// UTF-8 text. Structured files are displayed as sanitized JSON.
        text: String,
    },
    Database {
        #[serde(flatten)]
        source: DataSource,
        tables: Vec<String>,
    },
}

#[derive(Clone, Deserialize, Serialize)]
pub struct TablePage {
    pub source: String,
    pub table: String,
    pub columns: Vec<String>,
    /// Values in column order. Blobs are represented by byte counts.
    pub rows: Vec<Vec<Value>>,
    pub offset: u64,
    pub more: bool,
}

fn component(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 255
        && !s.starts_with('.')
        && !s.contains(['\\', ':'])
        && !s.contains(char::is_control)
}

fn path(s: &str) -> bool {
    s.len() <= 1024
        && s.split('/').count() <= 12
        && s.split('/').all(component)
        && (s.starts_with("Documents/")
            || s.starts_with("Library/Application Support/")
            || s.strip_prefix("Library/Preferences/")
                .is_some_and(|p| !p.contains('/') && p.ends_with(".plist")))
}

fn name(s: &str) -> bool {
    !s.is_empty() && s.len() <= 128 && !s.contains(char::is_control)
}

/// Validate management requests on both sides of the wire.
#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let args = args.as_object().ok_or(invalid)?;
    let valid = match cmd {
        "data_sources" => args.is_empty(),
        "data_content" | "data_table" => {
            let src = args.get("source").and_then(Value::as_str).is_some_and(path);
            if cmd == "data_content" {
                src && args.len() == 1
            } else {
                src && args
                    .keys()
                    .all(|k| matches!(k.as_str(), "source" | "table" | "offset" | "limit"))
                    && args.get("table").and_then(Value::as_str).is_some_and(name)
                    && args
                        .get("offset")
                        .is_none_or(|n| n.as_u64().is_some_and(|i| i <= 100_000))
                    && args
                        .get("limit")
                        .is_none_or(|n| n.as_u64().is_some_and(|i| (1..=50).contains(&i)))
            }
        }
        _ => false,
    };
    valid.then_some(()).ok_or(invalid)
}

impl Client {
    pub fn data_sources(&self, target: &Target) -> Result<SourceList> {
        let list: SourceList = decode(self.manage(Some(target), "data_sources", "", json!({}))?)?;
        if list.sources.len() > 128 || !list.sources.iter().all(|s| path(&s.source)) {
            return Err(malformed());
        }
        Ok(list)
    }

    pub fn data_content(&self, target: &Target, source: &str) -> Result<DataContent> {
        let args = json!({"source": source});
        validate("data_content", &args)?;
        let value = decode(self.manage(Some(target), "data_content", "", args)?)?;
        let valid = match &value {
            DataContent::File { source: s, .. } => s.source == source && s.kind != DataKind::Sqlite,
            DataContent::Database { source: s, tables } => {
                s.source == source
                    && s.kind == DataKind::Sqlite
                    && tables.len() <= 128
                    && tables.iter().all(|s| name(s))
            }
        };
        if !valid {
            return Err(malformed());
        }
        Ok(value)
    }

    /// Read one page of an ordinary table. Each call observes a fresh snapshot.
    pub fn data_table(
        &self,
        target: &Target,
        source: &str,
        table: &str,
        offset: u64,
        limit: u64,
    ) -> Result<TablePage> {
        let args = json!({"source": source, "table": table, "offset": offset, "limit": limit});
        validate("data_table", &args)?;
        let page: TablePage = decode(self.manage(Some(target), "data_table", "", args)?)?;
        if page.source != source
            || page.table != table
            || page.offset != offset
            || page.rows.len() as u64 > limit
            || page.columns.is_empty()
            || page.columns.len() > 128
            || page.rows.iter().any(|row| row.len() != page.columns.len())
            || (page.more && page.rows.len() as u64 != limit)
        {
            return Err(malformed());
        }
        Ok(page)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_paths_and_queries_outside_the_contract() {
        for source in [
            "../Documents/note.txt",
            "Documents/../state",
            "Documents/.hidden",
            "/Documents/note.txt",
            "Documents/\0file.db",
            "Documents//note.txt",
            "Library/Preferences/nested/file.plist",
            "Library/Caches/db.sqlite",
            "tmp/db",
        ] {
            assert!(validate("data_content", &json!({"source":source})).is_err());
        }
        let args = json!({"source":"Documents/items.db", "table":"order \"items\""});
        assert!(validate("data_table", &args).is_ok());
        for (k, v) in [
            ("sql", json!("SELECT 1")),
            ("offset", json!(-1)),
            ("offset", json!(100001)),
            ("limit", json!(51)),
            ("limit", json!(0)),
            ("limit", Value::Null),
            ("limit", json!(0.5)),
        ] {
            let mut bad = args.clone();
            bad[k] = v;
            assert!(validate("data_table", &bad).is_err());
        }
    }
}
