//! Ownership of unpublished copies. Store only a fingerprint of a relative
//! name and its local file identity. Never persist app filenames or contents.
use super::{Instance, Registry, db_error};
use appsim::wire::{Error, Result};
use rusqlite::{Connection, params};
use rustix::fs::{FileType, Stat};
use sha2::{Digest, Sha256};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

const INVALID: Error = Error("unsafe_storage");

// The table is an additive, private extension. Create it in the same
// transaction as admission, before the first directory can be created.
pub(super) fn prepare(tx: &Connection) -> Result<()> {
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS clone_entries (
             generation TEXT NOT NULL, proof BLOB NOT NULL,
             PRIMARY KEY (generation, proof)
         ) WITHOUT ROWID;",
    )
    .map_err(db_error)
}

pub(super) fn retire(tx: &Connection, run: &Instance) -> Result<()> {
    if run.reason.as_deref() == Some("cloned") && run.storage == "retained"
        || run.reason.as_deref() == Some("clone_failed") && run.storage == "disposed"
    {
        // An older installation may have admitted the attempt without a
        // ledger. It cannot authorize removal of any unrecorded children.
        prepare(tx)?;
        tx.execute(
            "DELETE FROM clone_entries WHERE generation=?1",
            [&run.generation],
        )
        .map_err(db_error)?;
    }
    Ok(())
}

fn proof(path: &Path, entry: &Stat) -> Result<[u8; 32]> {
    let kind = match FileType::from_raw_mode(entry.st_mode) {
        FileType::Directory => 1,
        FileType::RegularFile if entry.st_nlink == 1 => 2,
        _ => return Err(INVALID),
    };
    if entry.st_uid != crate::host::uid() || entry.st_mode & 0o077 != 0 {
        return Err(INVALID);
    }
    Ok(Sha256::new()
        .chain_update([kind])
        .chain_update(entry.st_dev.to_le_bytes())
        .chain_update(entry.st_ino.to_le_bytes())
        .chain_update(entry.st_birthtime.to_le_bytes())
        .chain_update(entry.st_birthtime_nsec.to_le_bytes())
        .chain_update(path.as_os_str().as_bytes())
        .finalize()
        .into())
}

#[derive(Clone, Copy)]
pub(crate) struct CloneLog<'a> {
    db: &'a Connection,
    generation: &'a str,
}

impl<'a> CloneLog<'a> {
    pub(crate) fn for_attempt(db: &'a Registry, run: &'a Instance) -> Option<Self> {
        (run.stage == "cloning" || run.reason.as_deref() == Some("clone_failed")).then_some(Self {
            db: &db.db,
            generation: &run.generation,
        })
    }

    pub(crate) fn remember(self, path: &Path, entry: &Stat) -> Result<()> {
        let key = proof(path, entry)?;
        self.db
            .execute(
                "INSERT INTO clone_entries (generation, proof) VALUES (?1, ?2)",
                params![self.generation, key],
            )
            .map_err(db_error)?;
        Ok(())
    }

    pub(crate) fn require(self, path: &Path, entry: &Stat) -> Result<()> {
        let key = proof(path, entry)?;
        let found = self
            .db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM clone_entries WHERE generation=?1 AND proof=?2)",
                params![self.generation, key],
                |row| row.get::<_, bool>(0),
            )
            .map_err(db_error)?;
        if !found {
            return Err(INVALID);
        }
        Ok(())
    }

    pub(crate) fn count(self) -> Result<u64> {
        self.db
            .query_row(
                "SELECT count(*) FROM clone_entries WHERE generation=?1",
                [self.generation],
                |row| row.get(0),
            )
            .map_err(db_error)
    }
}
