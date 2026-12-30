//! Source membership, destination custody and verification before publication.
use super::{INVALID, child_dir, open_dir, walk};
use crate::registry::{CloneLog, FileId, Instance, Registry};
use appsim::wire::Result;
use rustix::fs::{self as at, AtFlags, Mode, OFlags};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

// Integrity belongs to this publication only. Recovery uses the durable
// identity ledger for disposal and cannot turn a partial copy into a clone.
#[derive(PartialEq)]
struct Contents {
    length: u64,
    digest: [u8; 32],
}

fn stream(input: &mut File, mut output: impl Write, length: u64) -> Result<Contents> {
    let mut hash = Sha256::new();
    let mut left = length;
    let mut buffer = [0; 64 * 1024];
    while left > 0 {
        let size = left.min(buffer.len() as u64) as usize;
        let chunk = &mut buffer[..size];
        input.read_exact(chunk).map_err(|_| INVALID)?;
        output.write_all(chunk)?;
        hash.update(chunk);
        left -= size as u64;
    }
    if input.read(&mut buffer[..1])? != 0 {
        return Err(INVALID);
    }
    Ok(Contents {
        length,
        digest: hash.finalize().into(),
    })
}

// Every destination lookup starts at an open, verified directory. The
// source walk visits parents first, so an unseen or replaced intermediate
// directory cannot redirect writes outside the unpublished clone.
pub(super) struct CopyRoot<'a> {
    ledger: Option<CloneLog<'a>>,
    category: &'static str,
    dir: File,
    device: u64,
    directories: HashMap<PathBuf, FileId>,
}

impl<'a> CopyRoot<'a> {
    pub(super) fn new(
        base: &Path,
        identity: Option<FileId>,
        category: &'static str,
        ledger: Option<CloneLog<'a>>,
    ) -> Result<Self> {
        let path = &base.join(category);
        let dir = open_dir(path)?;
        let md = dir.metadata()?;
        if Some(FileId::from_metadata(&md)?) != identity {
            return Err(INVALID);
        }
        Ok(Self {
            dir,
            category,
            ledger,
            device: md.dev(),
            directories: HashMap::new(),
        })
    }

    fn parent(&self, path: &Path) -> Result<File> {
        let mut parent = self.dir.try_clone()?;
        let mut prefix = PathBuf::new();
        for component in path.parent().ok_or(INVALID)? {
            prefix.push(component);
            parent = child_dir(&parent, component)?;
            let actual = FileId::from_metadata(&parent.metadata()?)?;
            if self.directories.get(&prefix) != Some(&actual) {
                return Err(INVALID);
            }
        }
        Ok(parent)
    }

    pub(super) fn directory(&mut self, path: &Path) -> Result<()> {
        let parent = self.parent(path)?;
        let name = path.file_name().ok_or(INVALID)?;
        let created = match at::mkdirat(&parent, name, Mode::RWXU) {
            Ok(()) => true,
            Err(rustix::io::Errno::EXIST) => false,
            Err(_) => return Err(INVALID),
        };
        let opened = child_dir(&parent, name)?;
        if let Some(log) = self.ledger {
            let entry = at::fstat(&opened).map_err(|_| INVALID)?;
            let relative = Path::new(self.category).join(path);
            if created {
                log.remember(&relative, &entry)?;
            } else {
                log.require(&relative, &entry)?;
            }
        }
        if created {
            parent.sync_all()?;
        }
        let md = opened.metadata()?;
        if md.dev() != self.device {
            return Err(INVALID);
        }
        self.directories
            .insert(path.to_owned(), FileId::from_metadata(&md)?);
        Ok(())
    }

    fn copy(&self, path: &Path, source: &mut File) -> Result<Contents> {
        let parent = self.parent(path)?;
        let name = path.file_name().ok_or(INVALID)?;
        let flags =
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let mut out = File::from(
            at::openat(&parent, name, flags, Mode::RUSR | Mode::WUSR).map_err(|_| INVALID)?,
        );
        // Commit the identity before the first byte is copied. A crash
        // between creation and registration leaves an unknown entry, which
        // recovery must preserve.
        let entry = at::fstat(&out).map_err(|_| INVALID)?;
        self.ledger
            .ok_or(INVALID)?
            .remember(&Path::new(self.category).join(path), &entry)?;
        let expected = source.metadata()?.len();
        let contents = stream(source, &mut out, expected)?;
        out.sync_all()?;
        parent.sync_all()?;
        let final_parent = self.parent(path)?;
        let current =
            at::statat(&final_parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| INVALID)?;
        let md = out.metadata()?;
        if md.nlink() != 1 || current.st_dev as u64 != md.dev() || current.st_ino != md.ino() {
            return Err(INVALID);
        }
        Ok(contents)
    }
}

/// Each input and output is opened relative to a verified parent. No
/// source-provided path is resolved as an absolute destination.
pub fn clone_data(
    db: &Registry,
    source: &Instance,
    destination: &Instance,
    keychain: bool,
    permissions: bool,
) -> Result<()> {
    let input = source.verify_data(&db.root)?;
    let output = destination.verify_data(&db.root)?;
    let log = CloneLog::for_attempt(db, destination).ok_or(INVALID)?;
    let support = Path::new("Library/Application Support");
    let origin = support.join(source.prepared_bundle_id());
    let rebound = support.join(destination.prepared_bundle_id());
    if origin.parent() != Some(support) || rebound.parent() != Some(support) || origin == rebound {
        return Err(INVALID);
    }
    let mut before = Sha256::new();
    let mut files = HashMap::new();
    for (category, identity, dest_id) in [
        ("home", source.home_id, destination.home_id),
        ("state", source.state_id, destination.state_id),
    ] {
        let dir = open_dir(&input.join(category))?;
        let metadata = dir.metadata()?;
        if Some(FileId::from_metadata(&metadata)?) != identity {
            return Err(INVALID);
        }
        let mut target = CopyRoot::new(&output, dest_id, category, Some(log))?;
        sample(&mut before, Path::new(category), &dir)?;
        walk(
            &dir,
            metadata.dev(),
            Path::new(""),
            0,
            &mut |path, file, is_dir| {
                let entry = Path::new(category).join(path);
                let preference = sample(&mut before, &entry, file)?.is_some();
                let mut dst = path.to_owned();
                if category == "state" {
                    if !(keychain && path == Path::new("keychain.plist")
                        || permissions && path == Path::new("permissions.json"))
                    {
                        return Ok(());
                    }
                    if is_dir {
                        return Err(INVALID);
                    }
                } else if path.starts_with("tmp")
                    || path.starts_with("Library/Caches")
                    || path.starts_with("Library/Saved Application State")
                {
                    return Ok(());
                } else if path.starts_with(&rebound) {
                    // A source entry must never merge with a remapped directory.
                    return Err(INVALID);
                } else if let Ok(rest) = path.strip_prefix(&origin) {
                    // Some stores namespace their data under the prepared
                    // bundle ID. Rewrite only this leading directory component.
                    // The custody ledger fingerprints the exact relative bytes.
                    // Joining an empty suffix would add a trailing separator.
                    dst = if rest.as_os_str().is_empty() {
                        if !is_dir {
                            return Err(INVALID);
                        }
                        rebound.clone()
                    } else {
                        rebound.join(rest)
                    };
                } else if path.parent() == Some(Path::new("Library/Preferences")) {
                    if is_dir {
                        return Err(INVALID);
                    }
                    let name = path
                        .file_name()
                        .and_then(|name| name.to_str())
                        .ok_or(INVALID)?;
                    if let Some(domain) =
                        name.strip_suffix(&format!(".appsim-{}.plist", source.instance))
                    {
                        dst.set_file_name(format!(
                            "{domain}.appsim-{}.plist",
                            destination.instance
                        ));
                    }
                }
                if is_dir {
                    return target.directory(&dst);
                }
                if file.metadata()?.nlink() != 1 {
                    return Err(INVALID);
                }
                crate::host::pause("cloning", None);
                let contents = target.copy(&dst, file)?;
                if preference {
                    before.update(contents.digest);
                }
                files.insert(Path::new(category).join(dst), contents);
                Ok(())
            },
        )?;
        target.dir.sync_all()?;
    }
    crate::host::pause("clone-copied", None);
    inspect_copy(db, destination, Some(&mut files))?;
    if !files.is_empty() {
        return Err(INVALID);
    }
    // A descriptor can remain readable after its directory entry changes.
    // Walk the source again, including earlier siblings, before publication.
    let mut after = Sha256::new();
    for category in ["home", "state"] {
        let dir = open_dir(&input.join(category))?;
        sample(&mut after, Path::new(category), &dir)?;
        walk(
            &dir,
            dir.metadata()?.dev(),
            Path::new(""),
            0,
            &mut |path, file, _| {
                let entry = Path::new(category).join(path);
                if let Some(stamp) = sample(&mut after, &entry, file)? {
                    let length = u64::try_from(stamp.st_size).map_err(|_| INVALID)?;
                    let contents = stream(file, io::sink(), length)?;
                    let end = at::fstat(&*file).map_err(|_| INVALID)?;
                    if stamp.st_ctime != end.st_ctime || stamp.st_ctime_nsec != end.st_ctime_nsec {
                        return Err(INVALID);
                    }
                    after.update(contents.digest);
                }
                Ok(())
            },
        )?;
    }
    if before.finalize() != after.finalize() {
        return Err(INVALID);
    }
    source.verify_data(&db.root)?;
    destination.verify_data(&db.root)?;
    Ok(())
}

// The preferences service can change a plist's status time after exit
// without changing any bytes. For these files, append the actual digest
// from each pass instead. Keep every identity, access and size check.
fn sample(hash: &mut Sha256, path: &Path, file: &File) -> Result<Option<at::Stat>> {
    let name = path.as_os_str().as_bytes();
    let s = at::fstat(file).map_err(|_| INVALID)?;
    hash.update(name.len().to_le_bytes());
    hash.update(name);
    hash.update(s.st_dev.to_le_bytes());
    hash.update(s.st_ino.to_le_bytes());
    hash.update(s.st_birthtime.to_le_bytes());
    hash.update(s.st_birthtime_nsec.to_le_bytes());
    hash.update(s.st_mode.to_le_bytes());
    hash.update(s.st_uid.to_le_bytes());
    hash.update(s.st_gid.to_le_bytes());
    hash.update(s.st_nlink.to_le_bytes());
    hash.update(s.st_flags.to_le_bytes());
    hash.update(s.st_size.to_le_bytes());
    hash.update(s.st_mtime.to_le_bytes());
    hash.update(s.st_mtime_nsec.to_le_bytes());
    if path.parent() == Some(Path::new("home/Library/Preferences"))
        && path.extension().is_some_and(|ext| ext == "plist")
    {
        if at::FileType::from_raw_mode(s.st_mode) != at::FileType::RegularFile || s.st_nlink != 1 {
            return Err(INVALID);
        }
        return Ok(Some(s));
    }
    hash.update(s.st_ctime.to_le_bytes());
    hash.update(s.st_ctime_nsec.to_le_bytes());
    Ok(None)
}

pub fn verify_copy(db: &Registry, run: &Instance) -> Result<()> {
    inspect_copy(db, run, None)
}

fn inspect_copy(
    db: &Registry,
    run: &Instance,
    mut files: Option<&mut HashMap<PathBuf, Contents>>,
) -> Result<()> {
    if run.storage_id.is_none() {
        return Ok(());
    }
    let log = CloneLog::for_attempt(db, run).ok_or(INVALID)?;
    let base = run.verify_data(&db.root)?;
    let dir = open_dir(&base)?;
    let mut entries = 0_u64;
    walk(
        &dir,
        dir.metadata()?.dev(),
        Path::new(""),
        0,
        &mut |path, file, is_dir| {
            let root = if path == Path::new("home") {
                run.home_id
            } else if path == Path::new("state") {
                run.state_id
            } else {
                log.require(path, &at::fstat(&*file).map_err(|_| INVALID)?)?;
                if !is_dir && let Some(expected) = files.as_mut() {
                    let original = expected.remove(path).ok_or(INVALID)?;
                    if stream(file, io::sink(), original.length)? != original {
                        return Err(INVALID);
                    }
                }
                entries += 1;
                return Ok(());
            };
            if !is_dir || Some(FileId::from_metadata(&file.metadata()?)?) != root {
                return Err(INVALID);
            }
            Ok(())
        },
    )?;
    if entries != log.count()? {
        return Err(INVALID);
    }
    run.verify_data(&db.root)?;
    Ok(())
}
