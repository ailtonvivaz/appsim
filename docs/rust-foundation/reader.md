# Silent screen reader simulation

Use the Rust client to walk the accessibility tree, inspect the phrase for each
visible element, and check what a button actually does. Focus lives in one
client and one app generation. The client sends no speech to the host and
changes no system accessibility settings. Traversal follows the observed tree.
It does not reproduce a system screen reader's focus order, gestures, speech
queue or custom accessibility actions.

## Try the counter

On a supported Mac, build the engine and the two fixtures, then run the example
through the test harness. The example links only the client SDK.

```sh
cargo build --locked --release --bin appsim
cargo build --locked --release --no-default-features --example reader
bash fixtures/Counter/build.sh normal
bash fixtures/Announcements/build.sh
APPSIM_CLI=target/release/appsim python3 -B tests/reader.py
```

The counter starts at zero. Both **No effect** and **Increment** receive a
touch. Only **Increment** changes the label to one. The check reads the label
again and verifies it independently through another connection. A second
fixture posts three announcements, including the same text twice.

## Rust client

The caller owns the launch, lease, ticket and cleanup. Connect with a driver
grant for input or announcements. An observer can traverse and inspect text.
Create a new reader after relaunch. Here `driver` is an authenticated
`appsim::Client`, `target` identifies a ready counter, and `ticket` is a fresh
reservation held by the caller.

```rust
use appsim::{Client, Submission, Target};
use appsim::reader::{Direction, Reader};
use std::time::Duration;

fn check_counter(driver: &Client, target: &Target, ticket: &str)
    -> Result<(), Box<dyn std::error::Error>>
{
    let mut reader = Reader::new(driver.connect(target)?);
    let first = reader.navigate(Direction::First)?;
    assert_eq!(first.position, 1);
    assert_eq!(reader.focus("count")?.label.as_deref(), Some("0"));
    let button = reader.focus("increment")?;
    assert_eq!(button.phrase(), "Increment, button");
    match reader.activate(ticket, Duration::from_secs(2))? {
        Submission::New(_) => {}
        Submission::Prior(_) => return Err("check the original operation".into()),
    }
    assert_eq!(reader.focus("count")?.label.as_deref(), Some("1"));
    Ok(())
}
```

For asynchronous changes, poll the expected observation with a deadline.
Never retry input to make an assertion pass. If delivery is uncertain, check
`driver.operation(ticket)` using the original credential. Cancel an unused
reservation only after confirming its state is still `reserved`.

## JSON lines example

Run `target/release/examples/reader target/release/appsim` with a private pipe
for standard input and output. Send one UTF-8 object per line, including a
newline, up to 64 KiB per request. Replace placeholders in memory. Keep
credentials out of command arguments, source files and logs.

```jsonl
{"auth":"<driver credential>","instance":"<instance>","generation":"<generation>"}
{"cmd":"first"}
{"cmd":"next"}
{"cmd":"previous"}
{"cmd":"last"}
{"cmd":"focus","id":"increment"}
{"cmd":"read"}
{"cmd":"activate","ticket":"<fresh driver ticket>"}
{"cmd":"focus","id":"count"}
{"cmd":"reset"}
```

Wait for `{"ok":{"ready":true}}` before the first command. Each command returns
one object with `ok` or `error`. A reading contains `focus` and `phrase`. Treat
both as sensitive. The phrase uses the app's label and value, an English role
and any selected or disabled state. Secure fields omit their identifier,
label and value and say “secure text field”. Debug formatting omits app text.
Closing the pipe disconnects this reader. The owner still manages the app.

## Focus and activation

- **First** and **Last** select the ends. **Next** and **Previous** start there
  when focus is empty and stop at `reader_boundary` without wrapping. **Reset**
  clears only local focus. **Read** resolves focus in a fresh observation.
- **Focus** requires a unique identifier. Missing, repeated or hidden IDs
  return `reader_not_found`, `reader_ambiguous` or `reader_hidden` and clear the
  previous selection. Layout containers participate in uniqueness checks when
  advertised. They never receive focus. Covered, offscreen and empty frames
  are skipped. Disabled controls remain readable.
- An identified leaf can move across revisions while its ID stays unique and
  its role remains the same. Anonymous, duplicated and masked leaves can be
  traversed only within the current revision. A lost anchor clears focus and
  returns `reader_lost`. A complete empty tree returns `reader_empty`.
  `reader_partial` and `reader_moving` suspend traversal during incomplete
  observations, transitions or scrolling. No absence can be inferred then.
- **Activate** accepts enabled, uniquely identified buttons, switches, links,
  text fields and search fields. It waits for a stable center, requires an
  exact hit on the same leaf and compares its content, position, frame and
  geometry before sending one touch. Grouped or changed hits are rejected.
  The timeout bounds the stability wait. A screen can still change between
  inspection and dispatch. `dispatched` confirms delivery and `prior` refers to
  an existing operation. Neither proves the app changed.

## Opt-in announcement journal

Set `LaunchOptions.capture_announcements` to `Some(true)` at launch. Call
`reader.announcements()` or send `{"cmd":"announcements"}`. Each successful
read advances an independent cursor by up to 16 posts. Read again while
`more` is true. Resetting focus preserves that cursor. The reader retains no
copy of the returned text. The engine keeps up to 64 posts for 60 seconds.
Compare entry IDs and inspect `overwritten`, `expired` and `truncated` for
loss. Duplicate posts have distinct IDs. App-supplied announcements can
contain sensitive content even when the tree masks a field. A captured post
does not establish that anyone heard it. See the
[announcement protocol](protocol.md#accessibility-announcements).
