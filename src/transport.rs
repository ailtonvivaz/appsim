//! Absolute deadlines on pipes and Unix sockets. A peer that trickles one
//! byte per read cannot keep an incomplete message alive indefinitely.
use std::io::{self, Read, Write};
use std::os::fd::{AsFd, AsRawFd};
use std::time::{Duration, Instant};

pub struct Timed<T> {
    inner: T,
    until: Option<Instant>,
    nonblocking: bool,
}

impl<T: AsFd> AsFd for Timed<T> {
    fn as_fd(&self) -> std::os::fd::BorrowedFd<'_> {
        self.inner.as_fd()
    }
}

impl<T: AsFd> Timed<T> {
    pub fn new(inner: T) -> Self {
        Self {
            inner,
            until: None,
            nonblocking: false,
        }
    }

    /// Only set O_NONBLOCK on a private endpoint owned by this process.
    pub fn private(inner: T) -> io::Result<Self> {
        let fd = inner.as_fd().as_raw_fd();
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self {
            inner,
            until: None,
            nonblocking: true,
        })
    }

    pub fn until(&mut self, end: Option<Instant>) {
        self.until = end;
    }

    fn wait(&self, events: libc::c_short) -> io::Result<()> {
        let Some(end) = self.until else { return Ok(()) };
        let mut fd = libc::pollfd {
            fd: self.inner.as_fd().as_raw_fd(),
            events,
            revents: 0,
        };
        loop {
            let left = end.saturating_duration_since(Instant::now());
            if left == Duration::ZERO {
                return Err(io::ErrorKind::TimedOut.into());
            }
            let timeout = left.as_millis().clamp(1, i32::MAX as u128) as i32;
            let n = unsafe { libc::poll(&mut fd, 1, timeout) };
            if n > 0 {
                return Ok(());
            }
            if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() != io::ErrorKind::Interrupted {
                    return Err(err);
                }
            }
        }
    }
}

impl<T: AsFd + Read> Read for Timed<T> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        loop {
            self.wait(libc::POLLIN)?;
            match self.inner.read(buf) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && self.until.is_some() => continue,
                result => return result,
            }
        }
    }
}

impl<T: AsFd + Write> Write for Timed<T> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        let length = if self.nonblocking || self.until.is_none() {
            buf.len()
        } else {
            buf.len().min(512)
        };
        loop {
            self.wait(libc::POLLOUT)?;
            match self.inner.write(&buf[..length]) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && self.until.is_some() => continue,
                result => return result,
            }
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;
    #[test]
    fn a_partial_frame_does_not_renew_the_budget() {
        let (a, mut b) = UnixStream::pair().unwrap();
        b.write_all(b"{").unwrap();
        let mut timed = Timed::private(a).unwrap();
        timed.until(Some(Instant::now() + Duration::from_millis(40)));
        let mut input = io::BufReader::new(timed);
        assert_eq!(
            crate::wire::line(&mut input, 1024),
            Err(crate::wire::Error("deadline"))
        );
    }
}
