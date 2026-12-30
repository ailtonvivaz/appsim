mod agent;
mod app_data;
mod bundle;
mod endpoints;
mod engine;
mod history;
mod host;
mod macho;
mod orientation;
#[cfg(test)]
mod ownership;
mod parent;
mod registry;
mod run;
mod storage;
mod supervisor;

use appsim::transport::Timed;
use appsim::wire::{self, Error, Request, Result};
use serde_json::{Value, json};
use std::io::{self, BufRead, BufReader};
use std::os::fd::AsFd;
use std::process::ExitCode;
use std::time::{Duration, Instant};

fn output_pipe() -> Result<Timed<std::fs::File>> {
    let fd = io::stdout().as_fd().try_clone_to_owned()?;
    Ok(Timed::new(std::fs::File::from(fd)))
}

fn serve(live: bool) -> Result<u8> {
    let stdin = std::fs::File::from(io::stdin().as_fd().try_clone_to_owned()?);
    let mut input = BufReader::new(Timed::new(stdin));
    let mut output = output_pipe()?;
    let mut session = None;
    let mut control = engine::ControlSession::default();
    loop {
        // Idle sessions may wait. Start one absolute frame budget as soon
        // as the first byte arrives, even if the peer keeps trickling bytes.
        input.get_mut().until(None);
        if input.buffer().is_empty() {
            control.wait_input(input.get_ref(), &output)?;
        }
        input.fill_buf()?;
        input
            .get_mut()
            .until(Some(Instant::now() + Duration::from_secs(5)));
        let line = match wire::line(&mut input, wire::REQUEST_LIMIT) {
            Ok(Some(line)) => line,
            Ok(None) if live => return Ok(0),
            Ok(None) => return Err(Error("invalid_request")),
            Err(e) => return Err(e),
        };
        let request: Request =
            serde_json::from_slice(&line).map_err(|_| Error("invalid_request"))?;
        let mut video = None;
        let result = request.validate(live).and_then(|()| {
            if live {
                let binding = request.binding();
                match &session {
                    None if request.cmd != "hello" => return Err(Error("hello_required")),
                    Some(old) if old != &binding => return Err(Error("stale_generation")),
                    _ => {}
                }
                if request.cmd == "stream" {
                    control.disconnect();
                    let (header, channel) = engine::open_video(&request)?;
                    video = Some(channel);
                    return Ok(header);
                }
                let value = control.execute(&request)?;
                session = Some(binding);
                Ok(value)
            } else {
                engine::manage(&request)
            }
        });
        if live && request.cmd == "touch" && matches!(&result, Err(Error("outcome_unknown"))) {
            host::pause("late-reply", None);
        }
        // Once a reply starts, a failure can leave a partial frame in the
        // pipe. Never start a second write or append a diagnostic to it.
        output.until(Some(Instant::now() + Duration::from_secs(2)));
        let (written, status) = match result {
            Ok(value) => (wire::reply(&mut output, &request, value), 0),
            Err(error) => (
                wire::write(
                    &mut output,
                    &wire::envelope(&request, json!({"error":error.0})),
                ),
                error.status(),
            ),
        };
        if let Err(error) = written {
            return Ok(error.status());
        }
        if let Some(mut channel) = video {
            // The header switches stdout to binary framing until EOF.
            let _ = engine::relay_video(&mut channel, &mut output);
            return Ok(0);
        }
        if !live || request.cmd == "stream" {
            return Ok(status);
        }
    }
}

fn run() -> Result<u8> {
    match std::env::args().nth(1).as_deref() {
        Some("run") => run::run(std::env::args_os().skip(2)),
        Some("request") => serve(false),
        Some("control") => serve(true),
        Some("credentials") => {
            wire::write(&mut io::stdout(), &json!({"auth":appsim::credential()}))?;
            Ok(0)
        }
        Some("__supervise") => supervisor::run().map(|()| 0),
        Some("__parent") => parent::run().map(|()| 0),
        Some("--version") => {
            println!(
                "appsim {} (management 1, control 2)",
                env!("CARGO_PKG_VERSION")
            );
            Ok(0)
        }
        Some("--help") | None => {
            println!(
                "appsim run <app-dir> [--profile iphone-17-pro|iphone-15-pro|iphone-compact|iphone-large|ipad-11] [--language en-US|pt-BR]\n\
                 \x20          [--offline [--allow-loopback <port>]] [--synthetic-camera] [--synthetic-microphone]\n\
                 \x20           [--synthetic-biometrics] [--simulated-clock] [--synthetic-motion]\n\
                 \x20           [--synthetic-bluetooth] [--synthetic-notifications] [--sample-libraries]\n\
                 \x20           [--diagnostics] [--capture-audio] [--inspect-data] [--capture-network]\n\
                 \x20           [--loopback-proxy | --metro-port <port>]\n\
                 \x20          [--console-level debug|info|warning|error|fault] [--capture-announcements] [--app-rate 0|30..60]\n\
                 \x20          [--viewer <path>|--no-viewer] [--name <name>] [--duration <seconds>]\n\
                 appsim credentials | request | control | --version\n\
                request reads one JSON request from stdin. control reads a live JSON session.\n\
                See docs/rust-foundation/protocol.md for the wire contract."
            );
            Ok(0)
        }
        _ => Err(Error("invalid_command")),
    }
}

fn main() -> ExitCode {
    // All state, including sqlite auxiliary files, is private from creation.
    unsafe {
        libc::umask(0o077);
        // A client may ignore SIGCHLD. A process that waits for a direct
        // child must never inherit automatic reaping and risk PID reuse.
        libc::signal(libc::SIGCHLD, libc::SIG_DFL);
    }
    match run() {
        Ok(status) => ExitCode::from(status),
        Err(error) => {
            if let Ok(mut output) = output_pipe() {
                output.until(Some(Instant::now() + Duration::from_secs(2)));
                let _ = wire::write(&mut output, &json!({"id":Value::Null,"error":error.0}));
            }
            ExitCode::from(error.status())
        }
    }
}
