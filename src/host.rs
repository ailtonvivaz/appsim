//! Darwin-specific identity and process operations. A lookup failure is not proof of exit.
use appsim::wire::{Error, Result};
use serde::{Deserialize, Serialize};
use std::ffi::{CString, OsStr};
use std::io;
use std::mem::{MaybeUninit, size_of};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

pub fn continuous() -> u64 {
    clock(libc::CLOCK_MONOTONIC_RAW)
}

pub fn awake() -> u64 {
    clock(libc::CLOCK_UPTIME_RAW)
}

fn clock(id: libc::clockid_t) -> u64 {
    let mut time = MaybeUninit::uninit();
    // Darwin initializes both fields on success.
    let time = unsafe {
        assert_eq!(libc::clock_gettime(id, time.as_mut_ptr()), 0);
        time.assume_init()
    };
    time.tv_sec as u64 * 1000 + time.tv_nsec as u64 / 1_000_000
}

pub fn wall_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

// Fault injection is absent from normal builds, including release builds
// made with --all-features. The test observer can release a pause early.
pub fn pause(point: &str, child: Option<u32>) {
    pause_while(point, child, || true);
}

#[cfg(all(feature = "test-hooks", debug_assertions))]
pub fn pause_while(point: &str, child: Option<u32>, pending: impl Fn() -> bool) {
    use std::fs;
    let Some(root) = std::env::var_os("APPSIM_RUST_ROOT").map(PathBuf::from) else {
        return;
    };
    if !root.is_absolute() || !root.join(format!("wait-{point}")).is_file() {
        return;
    }
    let hit = root.join(format!("hit-{point}"));
    let tmp = root.join(format!("hit-{point}-{}", std::process::id()));
    let data = serde_json::json!({"pid":std::process::id(), "child":child});
    if fs::write(&tmp, data.to_string()).is_err() || fs::rename(&tmp, hit).is_err() {
        return;
    }
    let until = awake() + 12_000;
    while root.join(format!("wait-{point}")).is_file() && awake() < until && pending() {
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

#[cfg(not(all(feature = "test-hooks", debug_assertions)))]
#[inline]
pub fn pause_while(_: &str, _: Option<u32>, _: impl Fn() -> bool) {}

pub fn boot() -> Result<&'static str> {
    static ID: OnceLock<Option<String>> = OnceLock::new();
    ID.get_or_init(|| {
        let mut buf = [0; 64];
        let mut len = buf.len();
        let code = unsafe {
            libc::sysctlbyname(
                c"kern.bootsessionuuid".as_ptr(),
                buf.as_mut_ptr().cast(),
                &mut len,
                std::ptr::null_mut(),
                0,
            )
        };
        if code != 0 || len < 2 {
            return None;
        }
        Some(std::str::from_utf8(buf.get(..len - 1)?).ok()?.to_owned())
    })
    .as_deref()
    .ok_or(Error("identity_unavailable"))
}

pub fn uid() -> u32 {
    unsafe { libc::geteuid() }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Identity {
    pub pid: i32,
    pub start_us: u64,
    pub boot: String,
}

fn lookup(pid: i32) -> Result<Option<Identity>> {
    if pid <= 1 {
        return Err(Error("identity_unavailable"));
    }
    // The debug observer can hide one known process without claiming
    // it exited or inventing a replacement identity.
    #[cfg(all(feature = "test-hooks", debug_assertions))]
    if let Some(root) = std::env::var_os("APPSIM_RUST_ROOT").map(PathBuf::from)
        && root.is_absolute()
        && root.join(format!("withheld-identity-{pid}")).is_file()
    {
        return Err(Error("identity_unavailable"));
    }
    let mut info = MaybeUninit::<libc::proc_bsdinfo>::uninit();
    let size = size_of::<libc::proc_bsdinfo>() as i32;
    let count = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            info.as_mut_ptr().cast(),
            size,
        )
    };
    if count != size {
        if count == 0 && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) {
            return Ok(None);
        }
        return Err(Error("identity_unavailable"));
    }
    let info = unsafe { info.assume_init() };
    if info.pbi_status == libc::SZOMB {
        return Ok(None);
    }
    if info.pbi_pid != pid as u32 || info.pbi_uid != uid() || info.pbi_start_tvsec == 0 {
        return Err(Error("identity_unavailable"));
    }
    Ok(Some(Identity {
        pid,
        start_us: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
        boot: boot()?.to_owned(),
    }))
}

impl Identity {
    pub fn read(pid: u32) -> Result<Self> {
        lookup(pid as i32)?.ok_or(Error("process_exited"))
    }

    pub fn alive(&self) -> Result<bool> {
        if self.boot != boot()? {
            return Ok(false);
        }
        Ok(lookup(self.pid)?.as_ref() == Some(self))
    }

    pub fn verify_peer(&self, socket: &UnixStream) -> Result<()> {
        let mut pid: i32 = 0;
        let mut size = size_of::<i32>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(
                socket.as_raw_fd(),
                libc::SOL_LOCAL,
                libc::LOCAL_PEERPID,
                (&mut pid as *mut i32).cast(),
                &mut size,
            )
        };
        if rc != 0 || pid != self.pid || !self.alive()? {
            return Err(Error("denied"));
        }
        Ok(())
    }

    pub fn verify_engine(&self, socket: &UnixStream) -> Result<()> {
        self.verify_peer(socket)?;
        let mut path = [0u8; 4096];
        let n =
            unsafe { libc::proc_pidpath(self.pid, path.as_mut_ptr().cast(), path.len() as u32) };
        if n <= 0 || path.get(..n as usize) != Some(std::env::current_exe()?.as_os_str().as_bytes())
        {
            return Err(Error("denied"));
        }
        self.verify_peer(socket)
    }

    /// Called only after a crash, under both exclusive locks. A token captured
    /// *before* rechecking identity binds delivery to the verified process image.
    pub fn stop_orphan(&self, allowed_images: &[PathBuf]) -> Result<()> {
        self.stop_verified(allowed_images, || Ok(()))
    }

    pub fn stop_verified(
        &self,
        allowed_images: &[PathBuf],
        prove_custody: impl FnOnce() -> Result<()>,
    ) -> Result<()> {
        if !self.alive()? {
            return Ok(());
        }
        let mut token = audit_token(self.pid)?;
        let mut path = [0_u8; 4096];
        let count = unsafe {
            proc_pidpath_audittoken(&mut token, path.as_mut_ptr().cast(), path.len() as u32)
        };
        if count <= 0 || count as usize >= path.len() {
            return Err(Error("identity_unavailable"));
        }
        let image = Path::new(OsStr::from_bytes(&path[..count as usize]));
        if !allowed_images.iter().any(|p| p == image) || !self.alive()? {
            return Err(Error("identity_unavailable"));
        }
        prove_custody()?;
        let sent = unsafe { proc_signal_with_audittoken(&mut token, libc::SIGKILL) };
        if sent != 0 && self.alive()? {
            return Err(Error("cleanup_blocked"));
        }
        Ok(())
    }
}

/// Look only in the original supervisor's dedicated process group for
/// references to this generation's inherited interlock. Never enumerate
/// other process groups or choose a PID when there is more than one match.
pub fn gate_holder(group: i32, path: &Path) -> Result<Identity> {
    const PROC_PGRP_ONLY: u32 = 2;
    if group <= 1 {
        return Err(Error("identity_unavailable"));
    }
    let path = CString::new(path.as_os_str().as_bytes()).map_err(|_| Error("unsafe_storage"))?;
    let mut holders = [0_i32; 4];
    let size = unsafe {
        proc_listpidspath(
            PROC_PGRP_ONLY,
            group as u32,
            path.as_ptr(),
            0,
            holders.as_mut_ptr().cast(),
            std::mem::size_of_val(&holders) as i32,
        )
    };
    if size != size_of::<i32>() as i32
        || holders[0] <= 1
        || unsafe { libc::getpgid(holders[0]) } != group
    {
        return Err(Error("identity_unavailable"));
    }
    Identity::read(holders[0] as u32)
}

type AuditToken = [u32; 8];

unsafe extern "C" {
    fn proc_listpidspath(
        kind: u32,
        info: u32,
        path: *const libc::c_char,
        flags: u32,
        buffer: *mut libc::c_void,
        capacity: i32,
    ) -> i32;
    static mach_task_self_: u32;
    fn task_name_for_pid(host: u32, pid: i32, task: *mut u32) -> i32;
    fn mach_port_deallocate(task: u32, name: u32) -> i32;
    fn proc_pidpath_audittoken(token: *mut AuditToken, path: *mut libc::c_void, size: u32) -> i32;
    fn proc_signal_with_audittoken(token: *mut AuditToken, signal: i32) -> i32;
}

fn audit_token(pid: i32) -> Result<AuditToken> {
    const TASK_AUDIT_TOKEN: u32 = 15;
    let mut name = 0;
    let mut token = [0_u32; 8];
    let mut count = token.len() as u32;
    // The name port permits inspection only. Release it on every return path.
    let status = unsafe {
        let me = mach_task_self_;
        if task_name_for_pid(me, pid, &mut name) != 0 {
            return Err(Error("identity_unavailable"));
        }
        let status = libc::task_info(
            name,
            TASK_AUDIT_TOKEN,
            token.as_mut_ptr().cast(),
            &mut count,
        );
        mach_port_deallocate(me, name);
        status
    };
    if status != 0 || count != token.len() as u32 {
        return Err(Error("identity_unavailable"));
    }
    Ok(token)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replacing_an_image_after_lookup_invalidates_signal_delivery() {
        use std::io::{Read, Write};
        use std::process::{Command, Stdio};
        use std::time::{Duration, Instant};
        // The test controls both images. Keep the PID while replacing the
        // executable after the engine has obtained the kernel delivery token.
        let mut child = Command::new("/bin/sh")
            .env_clear()
            .args(["-c", "printf R && read -r go && exec /bin/sleep 10"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut ready = [0; 1];
        child.stdout.take().unwrap().read_exact(&mut ready).unwrap();
        assert_eq!(ready, *b"R");
        let mut input = child.stdin.take().unwrap();
        let pid = child.id() as i32;
        let current_image = || -> Result<PathBuf> {
            let mut path = [0_u8; 4096];
            let mut token = audit_token(pid)?;
            let n = unsafe {
                proc_pidpath_audittoken(&mut token, path.as_mut_ptr().cast(), path.len() as u32)
            };
            if n <= 0 || n as usize >= path.len() {
                return Err(Error("identity_unavailable"));
            }
            Ok(PathBuf::from(OsStr::from_bytes(&path[..n as usize])))
        };
        let mut replaced = false;
        let attempt = Identity::read(child.id()).and_then(|shell| {
            shell.stop_verified(&[current_image()?], || {
                input.write_all(b"go\n")?;
                let limit = Instant::now() + Duration::from_secs(2);
                while Instant::now() < limit {
                    if current_image().is_ok_and(|path| path == Path::new("/bin/sleep")) {
                        replaced = true;
                        return Ok(());
                    }
                    std::thread::sleep(Duration::from_millis(2));
                }
                Err(Error("deadline"))
            })
        });
        std::thread::sleep(Duration::from_millis(60));
        let survived = child.try_wait().unwrap().is_none();
        let _ = child.kill();
        child.wait().unwrap();
        assert!(replaced, "image replacement not observed: {attempt:?}");
        assert!(survived, "the replacement received a stale signal");
        assert!(matches!(attempt, Err(Error("cleanup_blocked")) | Ok(())));
    }

    #[test]
    fn mismatched_birth_cannot_receive_a_signal() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("5")
            .spawn()
            .unwrap();
        let identity = Identity::read(child.id());
        let result = identity.map(|mut stale| {
            stale.start_us += 1;
            stale.stop_orphan(&["/bin/sleep".into()])
        });
        let running = child.try_wait().unwrap().is_none();
        let _ = child.kill();
        child.wait().unwrap();
        assert!(running);
        result.unwrap().unwrap();
    }
}
