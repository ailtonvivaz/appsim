//! Optional Darwin diagnostics for the direct child. The parent still
//! uses its ordinary wait result for all lifecycle decisions.
use serde_json::{Value, json};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::process::Child;
use std::ptr;

pub(super) struct ExitObserver {
    queue: OwnedFd,
    child: u64,
}

impl ExitObserver {
    pub(super) fn attach(process: &Child) -> Option<Self> {
        // SAFETY: kqueue returns a new descriptor owned only by this parent.
        let fd = unsafe { libc::kqueue() };
        if fd < 0 {
            return None;
        }
        let queue = unsafe { OwnedFd::from_raw_fd(fd) };
        // SAFETY: F_SETFD takes an integer flag for the live descriptor.
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return None;
        }
        let child = u64::from(process.id());
        let change = libc::kevent64_s {
            ident: child,
            filter: libc::EVFILT_PROC,
            flags: libc::EV_ADD | libc::EV_CLEAR,
            fflags: libc::NOTE_EXEC | libc::NOTE_EXIT | libc::NOTE_EXIT_DETAIL,
            data: 0,
            udata: 0,
            ext: [0; 2],
        };
        // SAFETY: register one filter for the unreaped child with no output
        // buffer. Registration failure has no effect on the launch.
        let rc = unsafe {
            libc::kevent64(
                fd,
                &change,
                1,
                ptr::null_mut(),
                0,
                libc::KEVENT_FLAG_IMMEDIATE,
                ptr::null(),
            )
        };
        (rc == 0).then_some(Self { queue, child })
    }

    pub(super) fn finish(self, termination_requested: bool) -> Option<Value> {
        // Darwin coalesces NOTE_EXEC and NOTE_EXIT on the same filter. Read
        // it once after wait, with no extra polling during the app's life.
        let mut slot = std::mem::MaybeUninit::<libc::kevent64_s>::uninit();
        // SAFETY: no changes are submitted. A return of one initializes the
        // only event slot. KEVENT_FLAG_IMMEDIATE never waits for a new event.
        let count = unsafe {
            libc::kevent64(
                self.queue.as_raw_fd(),
                ptr::null(),
                0,
                slot.as_mut_ptr(),
                1,
                libc::KEVENT_FLAG_IMMEDIATE,
                ptr::null(),
            )
        };
        if count != 1 {
            return None;
        }
        let event = unsafe { slot.assume_init() };
        if event.ident != self.child
            || event.filter != libc::EVFILT_PROC
            || event.flags & libc::EV_ERROR != 0
        {
            return None;
        }
        observation(event.fflags, event.data, termination_requested)
    }
}

fn observation(flags: u32, data: i64, termination_requested: bool) -> Option<Value> {
    if flags & (libc::NOTE_EXEC | libc::NOTE_EXIT) == 0 {
        return None;
    }
    let mut report = json!({"termination_requested":termination_requested});
    if flags & libc::NOTE_EXEC != 0 {
        report["exec_observed"] = true.into();
    }
    // A signal alone is never a cause. Only use the kernel's explicit
    // detail bits and omit ambiguous or unrecognized combinations.
    let detail_flags = libc::NOTE_EXIT | libc::NOTE_EXIT_DETAIL;
    if flags & detail_flags == detail_flags
        && let Ok(bits) = u32::try_from(data)
    {
        match bits & libc::NOTE_EXIT_DETAIL_MASK {
            libc::NOTE_EXIT_MEMORY => report["detail"] = "memory".into(),
            libc::NOTE_EXIT_CSERROR => report["detail"] = "code_signature".into(),
            libc::NOTE_EXIT_DECRYPTFAIL => report["detail"] = "decryption".into(),
            _ => {}
        }
    }
    Some(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};

    #[test]
    fn only_explicit_and_unambiguous_kernel_details_are_reported() {
        let flags = libc::NOTE_EXIT | libc::NOTE_EXIT_DETAIL;
        for (bit, name) in [
            (libc::NOTE_EXIT_MEMORY, "memory"),
            (libc::NOTE_EXIT_CSERROR, "code_signature"),
            (libc::NOTE_EXIT_DECRYPTFAIL, "decryption"),
        ] {
            assert_eq!(
                observation(flags | libc::NOTE_EXEC, i64::from(bit | 9), true),
                Some(json!({"termination_requested":true,"exec_observed":true,"detail":name}))
            );
        }
        for (notes, data) in [
            (flags, 9),
            (flags, -1),
            (
                flags,
                i64::from(libc::NOTE_EXIT_CSERROR | libc::NOTE_EXIT_MEMORY),
            ),
            (libc::NOTE_EXIT, i64::from(libc::NOTE_EXIT_MEMORY)),
        ] {
            assert_eq!(
                observation(notes, data, false),
                Some(json!({"termination_requested":false}))
            );
        }
        assert!(
            observation(
                libc::NOTE_EXIT_DETAIL,
                i64::from(libc::NOTE_EXIT_MEMORY),
                true
            )
            .is_none()
        );
    }

    // Re-exec only this unit-test executable. Its input gate ensures the
    // filter is registered first, even if the test host is heavily loaded.
    #[test]
    #[ignore = "private participant in observes_only_the_child_image_replacement"]
    fn participant() {
        if std::env::var_os("APPSIM_EXIT_PARTICIPANT").is_none() {
            return;
        }
        let mut command = [0];
        std::io::stdin().read_exact(&mut command).unwrap();
        if command == [1] {
            let error = Command::new(std::env::current_exe().unwrap())
                .env_clear()
                .arg("--list")
                .exec();
            panic!("test image replacement failed: {error}");
        }
    }

    #[test]
    fn observes_only_the_child_image_replacement() {
        for replace in [false, true] {
            let mut child = Command::new(std::env::current_exe().unwrap())
                .env_clear()
                .env("APPSIM_EXIT_PARTICIPANT", "1")
                .args([
                    "--ignored",
                    "--exact",
                    "parent::exit_observer::tests::participant",
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            let observer = ExitObserver::attach(&child);
            let sent = child.stdin.take().unwrap().write_all(&[u8::from(replace)]);
            let status = child.wait().unwrap();
            sent.unwrap();
            assert!(status.success());
            let observer = observer.unwrap();
            // SAFETY: F_GETFD only inspects this test's own live queue.
            let flags = unsafe { libc::fcntl(observer.queue.as_raw_fd(), libc::F_GETFD) };
            assert!(flags >= 0 && flags & libc::FD_CLOEXEC != 0);
            let mut expected = json!({"termination_requested":false});
            if replace {
                expected["exec_observed"] = true.into();
            }
            assert_eq!(observer.finish(false), Some(expected));
        }
    }
}
