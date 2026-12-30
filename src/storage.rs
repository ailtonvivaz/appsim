//! Traversal of untrusted source directories. Every lookup is relative to
//! the open parent, including when an ancestor is concurrently replaced.
mod clone_copy;
use clone_copy::CopyRoot;
pub use clone_copy::{clone_data, verify_copy};

use crate::registry::{CloneLog, FileId, Instance, Registry};
use appsim::wire::{Error, Result};
use rustix::fs::{self as at, AtFlags, FileType, Mode, OFlags, RenameFlags};
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

const INVALID: Error = Error("unsafe_storage");

pub fn open_dir(path: &Path) -> Result<File> {
    Ok(OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?)
}

pub fn regular(path: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(INVALID);
    }
    Ok(file)
}

pub fn create(path: &Path, executable: bool) -> Result<File> {
    Ok(OpenOptions::new()
        .mode(if executable { 0o700 } else { 0o600 })
        .write(true)
        .create_new(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?)
}

pub fn write_new(path: &Path, data: &[u8], executable: bool) -> Result<()> {
    let mut file = create(path, executable)?;
    file.write_all(data)?;
    file.sync_all()?;
    Ok(())
}

pub fn visit(
    root: &Path,
    mut visitor: impl FnMut(&Path, &mut File, bool) -> Result<()>,
) -> Result<()> {
    let dir = open_dir(root)?;
    walk(&dir, dir.metadata()?.dev(), Path::new(""), 0, &mut visitor)
}

fn walk(
    dir: &File,
    device: u64,
    base: &Path,
    depth: usize,
    visitor: &mut impl FnMut(&Path, &mut File, bool) -> Result<()>,
) -> Result<()> {
    if depth > 80 {
        return Err(INVALID);
    }
    let entries = at::Dir::read_from(dir).map_err(|_| INVALID)?;
    let mut names = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|_| INVALID)?;
        let name = entry.file_name().to_bytes();
        if name != b"." && name != b".." {
            names.push(OsString::from_vec(name.to_vec()));
        }
    }
    names.sort_unstable();
    for name in names {
        let stat = at::statat(dir, &name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| INVALID)?;
        let mut flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK;
        let directory = match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory => {
                flags |= OFlags::DIRECTORY;
                true
            }
            FileType::RegularFile => false,
            _ => return Err(INVALID),
        };
        let mut file =
            File::from(at::openat(dir, &name, flags, Mode::empty()).map_err(|_| INVALID)?);
        let info = file.metadata()?;
        if info.dev() != device
            || info.ino() != stat.st_ino
            || (!directory && (!info.is_file() || info.nlink() != 1))
        {
            return Err(INVALID);
        }
        let relative = base.join(name);
        visitor(&relative, &mut file, directory)?;
        if directory {
            walk(&file, device, &relative, depth + 1, visitor)?;
        }
    }
    Ok(())
}

pub fn copy(source: &mut File, destination: &Path) -> Result<()> {
    let mut out = create(destination, false)?;
    io::copy(source, &mut out)?;
    Ok(())
}

fn staging_name(run: &Instance) -> String {
    format!(".allocating-{}", run.generation)
}

fn record_dir(parent: &File, name: &str) -> Result<FileId> {
    at::mkdirat(parent, name, Mode::RWXU).map_err(|_| INVALID)?;
    FileId::from_metadata(&child_dir(parent, name.as_ref())?.metadata()?)
}

// A staged allocation has never been handed to the app or the copier.
// Verify the open directory and its exact, empty children before either
// publishing it or rolling back an unsuccessful registry transaction.
fn staged_root(parent: &File, run: &Instance) -> Result<File> {
    let dir = child_dir(parent, staging_name(run).as_ref())?;
    if Some(FileId::from_metadata(&dir.metadata()?)?) != run.storage_id {
        return Err(INVALID);
    }
    verify_children(&dir, run, false)?;
    for entry in at::Dir::read_from(&dir).map_err(|_| INVALID)? {
        let entry = entry.map_err(|_| INVALID)?;
        let name = match entry.file_name().to_bytes() {
            b"." | b".." => continue,
            b"home" => "home",
            b"state" => "state",
            _ => return Err(INVALID),
        };
        let child = child_dir(&dir, name.as_ref())?;
        for item in at::Dir::read_from(&child).map_err(|_| INVALID)? {
            if !matches!(
                item.map_err(|_| INVALID)?.file_name().to_bytes(),
                b"." | b".."
            ) {
                return Err(INVALID);
            }
        }
    }
    Ok(dir)
}

fn rollback_allocation(parent: &File, run: &Instance) -> Result<()> {
    let dir = staged_root(parent, run)?;
    for (name, expected) in [("home", run.home_id), ("state", run.state_id)] {
        if let Some(id) = expected {
            if FileId::from_metadata(&child_dir(&dir, name.as_ref())?.metadata()?)? != id {
                return Err(INVALID);
            }
            at::unlinkat(&dir, name, AtFlags::REMOVEDIR).map_err(|_| INVALID)?;
        }
    }
    let name = staging_name(run);
    let check = child_dir(parent, name.as_ref())?;
    if Some(FileId::from_metadata(&check.metadata()?)?) != run.storage_id {
        return Err(INVALID);
    }
    at::unlinkat(parent, &name, AtFlags::REMOVEDIR).map_err(|_| INVALID)?;
    parent.sync_all()?;
    Ok(())
}

// Only the first allocation can leave an unpublished skeleton. A killed
// creator cannot confer ownership by filename. If no identity was durably
// recorded, preserve any directory and keep recovery blocked.
pub fn finish_allocation(db: &Registry, run: &Instance) -> Result<()> {
    if run.parent.is_some() {
        return Ok(());
    }
    let base = run.dir(&db.root);
    let instances = base.parent().ok_or(INVALID)?;
    let name = staging_name(run);
    let staged = existing_id(&instances.join(&name))?;
    if staged.is_none()
        && run.storage_id.is_none()
        && existing_id(&base)?.is_none()
        && run.home_id.is_none()
        && run.state_id.is_none()
    {
        return Ok(());
    }
    if let Some(id) = staged {
        if Some(id) != run.storage_id || run.home_id.is_none() || run.state_id.is_none() {
            return Err(INVALID);
        }
        let parent = open_dir(instances)?;
        let _verified = staged_root(&parent, run)?;
        at::renameat_with(
            &parent,
            &name,
            &parent,
            &run.instance,
            RenameFlags::NOREPLACE,
        )
        .map_err(|_| INVALID)?;
        parent.sync_all()?;
    }
    run.verify_data(&db.root)?;
    Ok(())
}

fn allocate_new(db: &Registry, run: &mut Instance) -> Result<()> {
    let parent = open_dir(&db.root.join("instances"))?;
    let name = staging_name(run);
    let mut candidate = run.clone();
    candidate.storage_id = Some(record_dir(&parent, &name)?);
    let save = (|| {
        let dir = child_dir(&parent, name.as_ref())?;
        if Some(FileId::from_metadata(&dir.metadata()?)?) != candidate.storage_id {
            return Err(INVALID);
        }
        candidate.home_id = Some(record_dir(&dir, "home")?);
        candidate.state_id = Some(record_dir(&dir, "state")?);
        dir.sync_all()?;
        parent.sync_all()?;
        crate::host::pause("allocation-created", None);
        staged_root(&parent, &candidate)?;
        db.save(&mut candidate)
    })();
    if let Err(error) = save {
        // An ambiguous commit must be resolved from durable state. Only the
        // unchanged reservation authorizes rollback of our empty skeleton.
        let stored = db.load(&run.instance)?;
        if stored.generation != run.generation
            || stored.revision != run.revision
            || stored.storage_id.is_some()
            || stored.home_id.is_some()
            || stored.state_id.is_some()
        {
            return Err(Error("cleanup_blocked"));
        }
        rollback_allocation(&parent, &candidate)?;
        return Err(error);
    }
    *run = candidate;
    crate::host::pause("allocation-recorded", None);
    finish_allocation(db, run)
}

pub fn allocate(db: &Registry, run: &mut Instance) -> Result<()> {
    let base = run.dir(&db.root);
    if run.storage_id.is_some() {
        run.verify_data(&db.root)?;
        // Only immutable, engine-managed preparation products can be replaced.
        for name in ["input", "prepared.app", "bin", "app.app"] {
            let path = base.join(name);
            if existing_id(&path)?.is_some() {
                fs::remove_dir_all(&path)?;
            }
        }
        // Persist the new launch gate without replacing any retained identity.
        db.save(run)?;
    } else {
        allocate_new(db, run)?;
    }
    let mut home = CopyRoot::new(&base, run.home_id, "home", CloneLog::for_attempt(db, run))?;
    for path in [
        "tmp",
        "Documents",
        "Library",
        "Library/Preferences",
        "Library/Caches",
    ] {
        home.directory(Path::new(path))?;
    }
    run.verify_data(&db.root)?;
    Ok(())
}

fn existing_id(path: &Path) -> Result<Option<FileId>> {
    match path.symlink_metadata() {
        Ok(_) => FileId::read(path).map(Some),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn child_dir(dir: &File, name: &std::ffi::OsStr) -> Result<File> {
    let flags = OFlags::DIRECTORY | OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    Ok(File::from(
        at::openat(dir, name, flags, Mode::empty()).map_err(|_| INVALID)?,
    ))
}

fn verify_children(dir: &File, run: &Instance, partially_removed: bool) -> Result<()> {
    for (name, expected) in [("home", run.home_id), ("state", run.state_id)] {
        match at::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
            Err(rustix::io::Errno::NOENT) if partially_removed || expected.is_none() => continue,
            Err(_) => return Err(INVALID),
            Ok(stat) if FileType::from_raw_mode(stat.st_mode) != FileType::Directory => {
                return Err(INVALID);
            }
            Ok(_) => {}
        }
        let opened = child_dir(dir, name.as_ref())?;
        if Some(FileId::from_metadata(&opened.metadata()?)?) != expected {
            return Err(INVALID);
        }
    }
    Ok(())
}

fn empty(
    dir: &File,
    device: u64,
    depth: usize,
    run: &Instance,
    base: &Path,
    ledger: Option<CloneLog<'_>>,
) -> Result<()> {
    if depth > 96 {
        return Err(INVALID);
    }
    for item in at::Dir::read_from(dir).map_err(|_| INVALID)? {
        let entry = item.map_err(|_| INVALID)?;
        let raw = entry.file_name().to_bytes();
        if raw == b"." || raw == b".." {
            continue;
        }
        let name = OsString::from_vec(raw.to_vec());
        let info = at::statat(dir, &name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| INVALID)?;
        let protected = depth == 0 && matches!(raw, b"home" | b"state");
        let relative = base.join(&name);
        if let Some(log) = ledger
            && !protected
        {
            log.require(&relative, &info)?;
        }
        if protected && FileType::from_raw_mode(info.st_mode) != FileType::Directory {
            return Err(INVALID);
        }
        let flags = if FileType::from_raw_mode(info.st_mode) == FileType::Directory {
            let sub = child_dir(dir, &name)?;
            let md = sub.metadata()?;
            if md.dev() != device || md.ino() != info.st_ino {
                return Err(INVALID);
            }
            if protected {
                let expected = if raw == b"home" {
                    run.home_id
                } else {
                    run.state_id
                };
                if Some(FileId::from_metadata(&md)?) != expected {
                    return Err(INVALID);
                }
            }
            empty(&sub, device, depth + 1, run, &relative, ledger)?;
            AtFlags::REMOVEDIR
        } else {
            AtFlags::empty()
        };
        let check = at::statat(dir, &name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| INVALID)?;
        if check.st_dev != info.st_dev || check.st_ino != info.st_ino {
            return Err(INVALID);
        }
        if let Some(log) = ledger
            && !protected
        {
            log.require(&relative, &check)?;
        }
        // Unlink a symlink itself, never traverse it.
        at::unlinkat(dir, &name, flags).map_err(|_| INVALID)?;
        crate::host::pause("removing", None);
    }
    Ok(())
}

// Decisions after a failed commit must reflect the last durable transition.
// In particular, an unsuccessful final save leaves removal recoverable.
fn publish_storage(db: &Registry, run: &mut Instance, state: &str) -> Result<()> {
    if run.storage != state {
        let mut next = run.clone();
        next.storage = state.into();
        db.save(&mut next)?;
        *run = next;
    }
    Ok(())
}

/// Caller holds both lifecycle locks. Never infer permission to erase a
/// directory from the name alone, including after an interrupted rename.
pub fn dispose(db: &Registry, run: &mut Instance) -> Result<()> {
    if run.storage == "disposed" {
        return Ok(());
    }
    if !run.quiescent() {
        return Err(Error("busy"));
    }
    let base = run.dir(&db.root);
    let trash = db.root.join("trash").join(&run.instance);
    let instances = open_dir(base.parent().unwrap())?;
    let bin = open_dir(trash.parent().unwrap())?;
    let name = base.file_name().ok_or(INVALID)?;
    let source = existing_id(&base)?;
    let target = existing_id(&trash)?;
    match (source, target) {
        (Some(id), None) if Some(id) == run.storage_id => {
            let original = child_dir(&instances, name)?;
            if FileId::from_metadata(&original.metadata()?)? != id {
                return Err(INVALID);
            }
            verify_children(&original, run, false)?;
            publish_storage(db, run, "disposing")?;
            crate::host::pause("disposing", None);
            let opened = child_dir(&instances, name)?;
            if FileId::from_metadata(&opened.metadata()?)? != id {
                return Err(INVALID);
            }
            verify_children(&opened, run, false)?;
            at::renameat_with(&instances, name, &bin, name, RenameFlags::NOREPLACE)
                .map_err(|_| INVALID)?;
            instances.sync_all()?;
            bin.sync_all()?;
            crate::host::pause("trashed", None);
        }
        (None, Some(id)) if run.storage == "disposing" && Some(id) == run.storage_id => {}
        (None, None) if run.storage == "disposing" || run.storage_id.is_none() => {
            publish_storage(db, run, "disposing")?;
        }
        _ => return Err(INVALID),
    }
    if let Some(id) = existing_id(&trash)? {
        if Some(id) != run.storage_id {
            return Err(INVALID);
        }
        let opened = child_dir(&bin, name)?;
        if FileId::from_metadata(&opened.metadata()?)? != id {
            return Err(INVALID);
        }
        verify_children(&opened, run, true)?;
        empty(
            &opened,
            opened.metadata()?.dev(),
            0,
            run,
            Path::new(""),
            CloneLog::for_attempt(db, run),
        )?;
        if FileId::from_metadata(&child_dir(&bin, name)?.metadata()?)? != id {
            return Err(INVALID);
        }
        at::unlinkat(&bin, name, AtFlags::REMOVEDIR).map_err(|_| INVALID)?;
        bin.sync_all()?;
        crate::host::pause("removed", None);
    }
    if existing_id(&base)?.is_some() || existing_id(&trash)?.is_some() {
        return Err(INVALID);
    }
    publish_storage(db, run, "disposed")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn traversal_rejects_links_and_non_regular_files() {
        let dir = tempfile::tempdir().unwrap();
        let link = dir.path().join("foreign");
        symlink("/", &link).unwrap();
        assert_eq!(visit(dir.path(), |_, _, _| unreachable!()), Err(INVALID));
        fs::remove_file(&link).unwrap();
        let _listener = std::os::unix::net::UnixListener::bind(&link).unwrap();
        assert_eq!(visit(dir.path(), |_, _, _| unreachable!()), Err(INVALID));
    }
}
