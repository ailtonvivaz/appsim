//! Opt-in lifecycle events. The schema has no slot for an input value,
//! a path, a screenshot, an environment variable or a raw app error.
use crate::registry::{Instance, db_error};
use appsim::wire::{Error, Result};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};

const WINDOW_MS: u64 = 60_000;
// Leave room for the surrounding JSON envelope under the response limit.
const LIMIT: usize = 4 * 1024 * 1024 - 4096;

pub const SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS events (
        sequence INTEGER PRIMARY KEY, generation TEXT NOT NULL, time_ms INTEGER NOT NULL,
        body TEXT NOT NULL, bytes INTEGER NOT NULL);
    CREATE INDEX IF NOT EXISTS event_id ON events(generation,sequence);
    CREATE INDEX IF NOT EXISTS event_age ON events(time_ms);
    CREATE TABLE IF NOT EXISTS event_counts (
        generation TEXT PRIMARY KEY, instance TEXT NOT NULL, dropped INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS prior_runs (
        generation TEXT PRIMARY KEY, instance TEXT NOT NULL, owner TEXT NOT NULL, status TEXT NOT NULL,
        finished_at INTEGER NOT NULL);";

pub fn purge(db: &Connection, id: &str) -> Result<()> {
    db.execute(
        "DELETE FROM events WHERE generation IN
        (SELECT generation FROM event_counts WHERE instance=?1)",
        [id],
    )
    .map_err(db_error)?;
    db.execute("DELETE FROM event_counts WHERE instance=?1", [id])
        .map_err(db_error)?;
    Ok(())
}

pub fn clear(db: &Connection, generation: &str) -> Result<()> {
    db.execute("DELETE FROM events WHERE generation=?1", [generation])
        .map_err(db_error)?;
    db.execute("DELETE FROM event_counts WHERE generation=?1", [generation])
        .map_err(db_error)?;
    Ok(())
}

fn prune(db: &Connection, generation: &str, now: u64, budget: usize) -> Result<()> {
    let mut dropped = db
        .execute(
            "DELETE FROM events WHERE generation=?1 AND time_ms<=?2",
            params![generation, now.saturating_sub(WINDOW_MS)],
        )
        .map_err(db_error)?;
    let mut bytes: usize = db
        .query_row(
            "SELECT coalesce(sum(bytes),0) FROM events WHERE generation=?1",
            [generation],
            |r| r.get(0),
        )
        .map_err(db_error)?;
    while bytes > budget {
        let (seq, size): (i64, usize) = db
            .query_row(
                "SELECT sequence,bytes FROM events
            WHERE generation=?1 ORDER BY sequence LIMIT 1",
                [generation],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(db_error)?;
        db.execute("DELETE FROM events WHERE sequence=?1", [seq])
            .map_err(db_error)?;
        bytes = bytes.checked_sub(size).ok_or(Error("unsafe_storage"))?;
        dropped += 1;
    }
    if dropped != 0 {
        db.execute(
            "UPDATE event_counts SET dropped=dropped+?2 WHERE generation=?1",
            params![generation, dropped],
        )
        .map_err(db_error)?;
    }
    Ok(())
}

fn record(
    db: &Connection,
    generation: &str,
    instance: &str,
    now: u64,
    body: &str,
    budget: usize,
) -> Result<()> {
    db.execute(
        "INSERT OR IGNORE INTO event_counts VALUES (?1,?2,0)",
        params![generation, instance],
    )
    .map_err(db_error)?;
    db.execute(
        "INSERT INTO events(generation,time_ms,body,bytes) VALUES (?1,?2,?3,?4)",
        params![generation, now, body, body.len() + 1],
    )
    .map_err(db_error)?;
    prune(db, generation, now, budget)
}

pub fn add(db: &Connection, run: &Instance, now: u64) -> Result<()> {
    if run.storage == "disposed" {
        return purge(db, &run.instance);
    }
    if !run.history {
        return Ok(());
    }
    let body = json!({"time_ms":now,"stage":run.stage,"health":run.health,"cleanup":run.cleanup,
        "revision":run.revision})
    .to_string();
    record(db, &run.generation, &run.instance, now, &body, LIMIT)
}

pub fn read(db: &Connection, generation: &str, now: u64) -> Result<Value> {
    prune(db, generation, now, LIMIT)?;
    let dropped: usize = db
        .query_row(
            "SELECT dropped FROM event_counts WHERE generation=?1",
            [generation],
            |r| r.get(0),
        )
        .optional()
        .map_err(db_error)?
        .unwrap_or(0);
    let mut query = db
        .prepare("SELECT body FROM events WHERE generation=?1 ORDER BY sequence")
        .map_err(db_error)?;
    let mut rows = query.query([generation]).map_err(db_error)?;
    let mut values = Vec::<Value>::new();
    while let Some(row) = rows.next().map_err(db_error)? {
        let entry: String = row.get(0).map_err(db_error)?;
        values.push(serde_json::from_str(&entry)?);
    }
    Ok(json!({"events":values,"dropped":dropped,"window_ms":WINDOW_MS,"max_bytes":LIMIT}))
}

pub fn maintain(db: &Connection, now: u64) -> Result<()> {
    let mut expired = db
        .prepare("SELECT DISTINCT generation FROM events WHERE time_ms<=?1")
        .map_err(db_error)?;
    let ids = expired
        .query_map([now.saturating_sub(WINDOW_MS)], |r| r.get::<_, String>(0))
        .map_err(db_error)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(db_error)?;
    for id in ids {
        prune(db, &id, now, LIMIT)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn actual_byte_limit_preserves_a_valid_bounded_reply() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        let entry = serde_json::to_string(&"x".repeat(LIMIT / 2)).unwrap();
        record(&db, "run", "instance", 100_000, &entry, LIMIT).unwrap();
        record(&db, "run", "instance", 100_001, &entry, LIMIT).unwrap();
        let result = read(&db, "run", 100_002).unwrap();
        assert_eq!(result["events"].as_array().unwrap().len(), 1);
        assert_eq!(result["dropped"], 1);
        assert!(serde_json::to_vec(&result).unwrap().len() < appsim::wire::JSON_LIMIT);
    }

    #[test]
    fn evictions_are_scoped_and_counted_on_both_clocks() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        let now = 100_000;
        for id in ["first", "other"] {
            for value in ["1", "2", "3"] {
                record(&db, id, id, now, value, 4).unwrap();
            }
            let live = read(&db, id, now).unwrap();
            assert_eq!(live["events"], json!([2, 3]));
            assert_eq!(live["dropped"], 1);
        }
        purge(&db, "first").unwrap();
        assert_eq!(read(&db, "first", now).unwrap()["dropped"], 0);
        let old = read(&db, "other", now + WINDOW_MS).unwrap();
        assert_eq!(old["events"], json!([]));
        assert_eq!(old["dropped"], 3);
        clear(&db, "other").unwrap();
        assert_eq!(read(&db, "other", now).unwrap()["dropped"], 0);
    }
}
