//! Pipe JSON lines to this silent client. See docs/rust-foundation/reader.md.
use appsim::reader::{Direction, Reader};
use appsim::{Client, ClientError, Result, Submission, Target};
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};
use std::time::Duration;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Connection {
    auth: String,
    instance: String,
    generation: String,
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case", deny_unknown_fields)]
enum Action {
    First,
    Next,
    Previous,
    Last,
    Focus { id: String },
    Read,
    Reset,
    Activate { ticket: String },
    Announcements,
}

fn perform(reader: &mut Reader, line: &[u8]) -> Result<Value> {
    let command =
        serde_json::from_slice(line).map_err(|_| ClientError("invalid_request".into()))?;
    let focus = match command {
        Action::First => reader.navigate(Direction::First)?,
        Action::Next => reader.navigate(Direction::Next)?,
        Action::Previous => reader.navigate(Direction::Previous)?,
        Action::Last => reader.navigate(Direction::Last)?,
        Action::Focus { id } => reader.focus(&id)?,
        Action::Read => reader.read()?,
        Action::Reset => {
            reader.reset();
            return Ok(json!({"reset":true}));
        }
        Action::Activate { ticket } => {
            return Ok(match reader.activate(&ticket, Duration::from_secs(2))? {
                Submission::New(receipt) => json!({"dispatched":true,"sequence":receipt.sequence}),
                Submission::Prior(_) => json!({"prior":true}),
            });
        }
        Action::Announcements => return Ok(json!(reader.announcements()?)),
    };
    Ok(json!({"focus":focus,"phrase":focus.phrase()}))
}

fn record(input: &mut impl BufRead) -> io::Result<Option<Vec<u8>>> {
    let mut line = Vec::new();
    match input.take(65537).read_until(b'\n', &mut line)? {
        0 => Ok(None),
        1..=65536 if line.ends_with(b"\n") => Ok(Some(line)),
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

fn reply(result: Result<Value>) -> io::Result<()> {
    let response = match result {
        Ok(value) => json!({"ok":value}),
        Err(code) => json!({"error":code.0}),
    };
    let mut output = io::stdout().lock();
    writeln!(output, "{response}")?;
    output.flush()
}

fn main() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let Some(engine) = args.next().filter(|_| args.next().is_none()) else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "usage: reader <appsim>",
        ));
    };
    let mut input = io::stdin().lock();
    let Some(Connection {
        auth,
        instance,
        generation,
    }) = record(&mut input)?.and_then(|line| serde_json::from_slice(&line).ok())
    else {
        return reply(Err(ClientError("invalid_request".into())));
    };
    let mut reader = match Client::new(engine, auth).connect(&Target {
        instance,
        generation,
    }) {
        Ok(control) => Reader::new(control),
        Err(e) => return reply(Err(e)),
    };
    reply(Ok(json!({"ready":true})))?;
    while let Some(line) = record(&mut input)? {
        reply(perform(&mut reader, &line))?;
    }
    Ok(())
}
