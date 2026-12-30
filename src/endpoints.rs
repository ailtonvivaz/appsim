//! Publish the supervisor's two Unix listeners and its emergency peer
//! record only after their independent identities are durable. A name
//! reused after termination never authorizes a second removal.
use crate::registry::{Instance, Registry};
use crate::{host, storage};
use appsim::wire::{Error, Result};
use rustix::fs::{self as at, AtFlags, FileType, Mode, OFlags, RenameFlags};
use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::Read;
use std::os::unix::net::UnixListener;

const INVALID: Error = Error("unsafe_storage");

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Management,
    Live,
    Peer,
}
const ALL: [Kind; 3] = [Kind::Management, Kind::Live, Kind::Peer];

impl Kind {
    fn name(self, generation: &str) -> String {
        let suffix = match self {
            Kind::Management => "manage.sock",
            Kind::Live => "live.sock",
            Kind::Peer => "peer",
        };
        format!("{generation}.{suffix}")
    }

    fn names(self, run: &Instance) -> (String, String) {
        let name = self.name(&run.generation);
        (format!(".pending-{name}"), name)
    }
}

pub fn socket_name(generation: &str, management: bool) -> String {
    if management {
        Kind::Management
    } else {
        Kind::Live
    }
    .name(generation)
}

#[derive(Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
struct Identity {
    device: u64,
    inode: u64,
    birth: (i64, i64),
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub struct Bindings([Option<Identity>; 3]);

fn identity(info: &at::Stat, kind: Kind) -> Result<Identity> {
    let expected = if kind == Kind::Peer {
        FileType::RegularFile
    } else {
        FileType::Socket
    };
    if FileType::from_raw_mode(info.st_mode) != expected
        || info.st_uid != host::uid()
        || info.st_nlink != 1
        || info.st_mode & 0o077 != 0
    {
        return Err(INVALID);
    }
    Ok(Identity {
        device: info.st_dev as u64,
        inode: info.st_ino,
        birth: (info.st_birthtime, info.st_birthtime_nsec),
    })
}

fn lookup(dir: &File, name: &str, kind: Kind) -> Result<Option<Identity>> {
    match at::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(stat) => identity(&stat, kind).map(Some),
        Err(rustix::io::Errno::NOENT) => Ok(None),
        Err(_) => Err(INVALID),
    }
}

fn verify_peer(dir: &File, name: &str, expected: Identity, run: &Instance) -> Result<()> {
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let peer = File::from(at::openat(dir, name, flags, Mode::empty()).map_err(|_| INVALID)?);
    if identity(&at::fstat(&peer).map_err(|_| INVALID)?, Kind::Peer)? != expected {
        return Err(INVALID);
    }
    let mut data = vec![];
    peer.take(1025).read_to_end(&mut data)?;
    if data.len() > 1024 || data != serde_json::to_vec(run.supervisor.as_ref().ok_or(INVALID)?)? {
        return Err(INVALID);
    }
    Ok(())
}

// Allow either side of an interrupted rename and a previously completed
// unlink. Reject two entries, unrecorded files and mixed identities.
fn current(dir: &File, kind: Kind, run: &Instance) -> Result<Option<String>> {
    let (pending, name) = kind.names(run);
    let (path, id) = match (lookup(dir, &pending, kind)?, lookup(dir, &name, kind)?) {
        (None, None) => return Ok(None),
        (Some(id), None) => (pending, id),
        (None, Some(id)) => (name, id),
        (Some(_), Some(_)) => return Err(INVALID),
    };
    if Some(id) != run.endpoints.0[kind as usize] {
        return Err(INVALID);
    }
    if kind == Kind::Peer {
        verify_peer(dir, &path, id, run)?;
    }
    Ok(Some(path))
}

pub fn ensure_absent(db: &Registry, run: &Instance) -> Result<()> {
    let dir = storage::open_dir(&db.root)?;
    for kind in ALL {
        let (pending, name) = kind.names(run);
        if lookup(&dir, &pending, kind)?.is_some() || lookup(&dir, &name, kind)?.is_some() {
            return Err(INVALID);
        }
    }
    Ok(())
}

// The supervisor is the only process that binds. Its cwd is already the
// private engine root, so long absolute paths do not exceed sun_path.
pub fn publish(db: &Registry, run: &mut Instance) -> Result<[UnixListener; 2]> {
    let dir = storage::open_dir(&db.root)?;
    ensure_absent(db, run)?;
    let mut bind = |kind: Kind| -> Result<UnixListener> {
        let (pending, _) = kind.names(run);
        let listener = UnixListener::bind(&pending)?;
        run.endpoints.0[kind as usize] = Some(lookup(&dir, &pending, kind)?.ok_or(INVALID)?);
        Ok(listener)
    };
    let listeners = [bind(Kind::Management)?, bind(Kind::Live)?];
    let (pending, _) = Kind::Peer.names(run);
    let peer = storage::create(&db.root.join(&pending), false)?;
    run.endpoints.0[Kind::Peer as usize] = Some(identity(
        &at::fstat(&peer).map_err(|_| INVALID)?,
        Kind::Peer,
    )?);
    serde_json::to_writer(&peer, run.supervisor.as_ref().ok_or(INVALID)?)?;
    peer.sync_all()?;
    dir.sync_all()?;
    db.save(run)?;
    host::pause("endpoints-recorded", None);
    for kind in ALL {
        let (pending, name) = kind.names(run);
        if current(&dir, kind, run)?.as_deref() != Some(&pending) {
            return Err(INVALID);
        }
        at::renameat_with(&dir, &pending, &dir, &name, RenameFlags::NOREPLACE)
            .map_err(|_| INVALID)?;
        if current(&dir, kind, run)?.as_deref() != Some(&name) {
            return Err(INVALID);
        }
    }
    dir.sync_all()?;
    Ok(listeners)
}

/// Owner and parent locks are held. Preflight the whole set, then withdraw
/// each path and verify the moved entry again immediately before unlink.
pub fn remove(db: &Registry, run: &Instance) -> Result<()> {
    let dir = storage::open_dir(&db.root)?;
    for kind in ALL {
        current(&dir, kind, run)?;
    }
    for kind in ALL {
        let Some(path) = current(&dir, kind, run)? else {
            continue;
        };
        let (pending, _) = kind.names(run);
        if path != pending {
            at::renameat_with(&dir, &path, &dir, &pending, RenameFlags::NOREPLACE)
                .map_err(|_| INVALID)?;
        }
        if current(&dir, kind, run)?.as_deref() != Some(&pending) {
            return Err(INVALID);
        }
        at::unlinkat(&dir, &pending, AtFlags::empty()).map_err(|_| INVALID)?;
        if kind == Kind::Management {
            host::pause("endpoint-removed", None);
        }
    }
    dir.sync_all()?;
    ensure_absent(db, run)
}
