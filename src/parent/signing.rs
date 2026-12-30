//! One private signing operation at a time. The parent remains available
//! for lease renewal, supervisor loss and cancellation while codesign runs.
use super::spawn_protected;
use crate::host;
use crate::registry::Instance;
use appsim::wire::{Error, Result};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const TOOL_LIMIT_MS: u64 = 10_000;

pub(super) struct Job {
    cancel: Arc<AtomicBool>,
    worker: Option<JoinHandle<Result<()>>>,
}

impl Job {
    pub(super) fn start(base: PathBuf, run: Instance, path: PathBuf) -> Result<Self> {
        let cancel = Arc::new(AtomicBool::new(false));
        let token = cancel.clone();
        let worker = thread::Builder::new().spawn(move || sign(&base, &run, &path, &token))?;
        Ok(Self {
            cancel,
            worker: Some(worker),
        })
    }

    pub(super) fn complete(&mut self) -> Result<bool> {
        let worker = self.worker.as_ref().ok_or(Error("invalid_request"))?;
        if !worker.is_finished() {
            return Ok(false);
        }
        let worker = self.worker.take().ok_or(Error("invalid_request"))?;
        worker.join().map_err(|_| Error("signing_failed"))??;
        Ok(true)
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        if let Some(worker) = self.worker.take() {
            self.cancel.store(true, Ordering::Release);
            let _ = worker.join();
        }
    }
}

/// Keep custody of an unfinished tool on every return path, including unwind.
struct Tool(Child);

impl Drop for Tool {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

fn sign(base: &Path, run: &Instance, path: &Path, cancel: &AtomicBool) -> Result<()> {
    let live = || !cancel.load(Ordering::Acquire) && host::continuous() < run.launch_deadline();
    let prepared = base.join("prepared.app");
    if !path.starts_with(&prepared) || path.canonicalize()? != path {
        return Err(Error("denied"));
    }
    for flags in [["-f", "-s", "-"], ["--verify", "--strict", "--verbose=0"]] {
        if flags[0] == "--verify" {
            host::pause_while("before-verify", None, live);
        }
        let mut command = Command::new("/usr/bin/codesign");
        // WebKit requires a network client even for a loopback form. Grant
        // this only to the outer bundle with an explicit offline exception.
        // The launcher still denies other sockets. The agent pins the same
        // destination on embedded web views before navigation.
        if path == prepared && flags[0] == "-f" && run.offline && run.loopback_port.is_some() {
            let entitlements = base.join("bin/local-client.plist");
            crate::storage::write_new(
                &entitlements,
                include_bytes!("../../native/local-client.plist"),
                false,
            )?;
            command.arg("--entitlements").arg(entitlements);
        }
        command
            .env_clear()
            .args(flags)
            .arg(path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if !live() {
            return Err(Error("canceled"));
        }
        let mut tool = Tool(spawn_protected(&mut command, base, run, false)?);
        let end = host::awake() + TOOL_LIMIT_MS;
        host::pause_while("signing", Some(tool.0.id()), || {
            live() && host::awake() < end
        });
        loop {
            if !live() {
                return Err(Error("canceled"));
            }
            if host::awake() >= end {
                return Err(Error("signing_timeout"));
            }
            if let Some(status) = tool.0.try_wait()? {
                if !status.success() {
                    return Err(Error("signing_failed"));
                }
                break;
            }
            thread::sleep(Duration::from_millis(5));
        }
    }
    Ok(())
}
