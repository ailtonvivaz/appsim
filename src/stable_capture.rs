//! Sample verified PNGs and complete trees under a single time budget.
use crate::{Capture, ClientError, Control, Result, Tree, malformed, wire};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

const POLL: Duration = Duration::from_millis(50);

fn deadline() -> ClientError {
    ClientError("deadline".into())
}

/// Older peers only accept an unscaled shot and omit the returned scale.
fn requested_scale(hello: &Value, scale: u8) -> Result<Option<u8>> {
    if !(1..=3).contains(&scale) {
        return Err(ClientError("invalid_request".into()));
    }
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    if !["tree", "shot"]
        .iter()
        .all(|cmd| commands.iter().any(|c| c == *cmd))
    {
        return Err(ClientError("unsupported".into()));
    }
    match hello.get("capture_scales") {
        None if scale == 1 => Ok(None),
        None => Err(ClientError("unsupported".into())),
        Some(raw) => {
            let scales = raw.as_array().ok_or_else(malformed)?;
            if !scales.iter().all(Value::is_u64) {
                return Err(malformed());
            }
            if !scales.iter().any(|s| s == scale) {
                return Err(ClientError("unsupported".into()));
            }
            Ok(Some(scale))
        }
    }
}

impl Control {
    /// Return the last verified PNG after matching observations span the quiet
    /// interval. Each image must agree with a complete, stationary tree. A
    /// final tree confirms the same geometry and revision after the last shot.
    ///
    /// Use scale 1, 2 or 3 and positive durations. This only observes the
    /// app. It cannot predict future updates or changes between samples.
    /// Returns a deadline error when stability cannot be established in time.
    /// An in-flight read may take longer to drain but can never qualify late.
    pub fn wait_for_stable_screenshot(
        &mut self,
        scale: u8,
        quiet: Duration,
        timeout: Duration,
    ) -> Result<Capture> {
        let start = Instant::now();
        let scale = requested_scale(&self.hello, scale)?;
        wait(
            scale,
            quiet,
            timeout,
            || start.elapsed(),
            std::thread::sleep,
            |cmd, args, budget| {
                let mut request = self.client.request(Some(&self.target), cmd, "", args);
                request.v = 2;
                request.timeout_ms = budget;
                match self.pipe.exchange(&request) {
                    // Retry only a correlated rejection. A lost response
                    // permanently closes the underlying control channel.
                    Err(error)
                        if !self.pipe.closed
                            && matches!(
                                error.0.as_str(),
                                "busy"
                                    | "not_ready"
                                    | "no_surface"
                                    | "ui_stalled"
                                    | "deadline"
                                    | "stale_geometry"
                            ) =>
                    {
                        Ok(None)
                    }
                    result => result.map(Some),
                }
            },
        )
    }
}

#[derive(PartialEq)]
struct Snapshot {
    revision: String,
    // Preserve the complete metadata, including orientation and display
    // scale. Equal rounded PNG dimensions alone do not identify a surface.
    geometry: Value,
    nodes: Vec<Value>,
}

fn snapshot(reply: Option<Value>) -> Result<Option<Snapshot>> {
    let Some(mut raw) = reply else {
        return Ok(None);
    };
    if !wire::sanitize_tree(&mut raw, false) {
        return Err(malformed());
    }
    let geometry = raw["geometry"].clone();
    let tree = Tree::parse(raw)?;
    if tree.partial || tree.scrolling || tree.transitioning {
        return Ok(None);
    }
    Ok(Some(Snapshot {
        revision: tree.revision,
        geometry,
        nodes: tree.nodes,
    }))
}

fn wait(
    scale: Option<u8>,
    quiet: Duration,
    timeout: Duration,
    elapsed: impl Fn() -> Duration,
    mut sleep: impl FnMut(Duration),
    mut exchange: impl FnMut(&str, Value, u64) -> Result<Option<Value>>,
) -> Result<Capture> {
    if quiet.is_zero() || timeout.is_zero() {
        return Err(ClientError("invalid_request".into()));
    }
    if quiet >= timeout {
        return Err(deadline());
    }
    let mut sequence = 0;
    let mut read = |cmd: &str| -> Result<Option<Value>> {
        let args = match (cmd, scale) {
            ("shot", Some(scale)) => json!({"scale":scale}),
            _ => json!({}),
        };
        let budget = timeout.saturating_sub(elapsed()).as_millis();
        if budget == 0 {
            return Err(deadline());
        }
        let reply = exchange(cmd, args, budget.min(u128::from(wire::MAX_TIMEOUT)) as u64)?;
        if elapsed() >= timeout {
            return Err(deadline());
        }
        if let Some(raw) = &reply {
            sequence = raw["sequence"]
                .as_u64()
                .filter(|&n| n > sequence)
                .ok_or_else(malformed)?;
        }
        Ok(reply)
    };

    let mut first: Option<(Duration, Snapshot, Capture)> = None;
    loop {
        let mut delay = POLL;
        let tree = snapshot(read("tree")?)?;
        let requested = elapsed();
        let current = if let Some(tree) = tree
            && let Some(raw) = read("shot")?
        {
            let aligned = raw["geometry"] == tree.geometry;
            let image = Capture::decode(raw, scale)?;
            aligned.then_some((tree, image))
        } else {
            None
        };
        let observed = elapsed();
        if observed >= timeout {
            return Err(deadline());
        }
        match (&first, current) {
            (Some((since, prior, previous)), Some((tree, image)))
                if *prior == tree && previous.scale == image.scale && previous.png == image.png =>
            {
                // Transport latency cannot establish stability. The later
                // shot must start a full interval after the first completed.
                if requested.saturating_sub(*since) >= quiet {
                    if snapshot(read("tree")?)?.as_ref() == Some(&tree) && elapsed() < timeout {
                        return Ok(image);
                    }
                    first = None;
                } else {
                    let left = quiet.saturating_sub(observed.saturating_sub(*since));
                    delay = POLL.min(left.max(Duration::from_millis(1)));
                }
            }
            (_, other) => {
                first = other.map(|(tree, image)| (observed, tree, image));
                if first.is_some() {
                    delay = POLL.min(quiet.max(Duration::from_millis(1)));
                }
            }
        }
        let remaining = timeout.saturating_sub(elapsed());
        if remaining.is_zero() {
            return Err(deadline());
        }
        sleep(delay.min(remaining));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine, engine::general_purpose::STANDARD};
    use sha2::{Digest, Sha256};
    use std::cell::Cell;

    fn reply(cmd: &str, n: u64, color: u8) -> Value {
        let geometry = json!({"width":3,"height":2,"revision":8,"scale":3,"orientation":1});
        if cmd == "tree" {
            return json!({"sequence":n,"geometry":geometry,"revision":"a".repeat(64),
                "partial":false,"nodes":[{"role":"image","frame":[0,0,3,2]}]});
        }
        let mut data = Vec::new();
        png::Encoder::new(&mut data, 3, 2)
            .write_header()
            .unwrap()
            .write_image_data(&[color; 6])
            .unwrap();
        json!({"sequence":n,"geometry":geometry,"scale":1,"length":data.len(),
            "data":STANDARD.encode(&data),"sha256":format!("{:x}",Sha256::digest(&data))})
    }

    fn simulate(
        quiet_ms: u64,
        timeout_ms: u64,
        mut next: impl FnMut(&str, u64, &Cell<Duration>) -> Result<Option<Value>>,
    ) -> (Result<Capture>, u64, String) {
        let clock = Cell::new(Duration::ZERO);
        let mut trace = String::new();
        let result = wait(
            Some(1),
            Duration::from_millis(quiet_ms),
            Duration::from_millis(timeout_ms),
            || clock.get(),
            |delay| {
                assert!(delay > Duration::ZERO && delay <= POLL);
                clock.set(clock.get() + delay);
            },
            |cmd, args, budget| {
                assert_eq!(
                    budget,
                    wire::MAX_TIMEOUT.min(timeout_ms - clock.get().as_millis() as u64)
                );
                match cmd {
                    "tree" => {
                        assert_eq!(args, json!({}));
                        trace.push('t');
                    }
                    "shot" => {
                        assert_eq!(args, json!({"scale":1}));
                        trace.push('s');
                    }
                    _ => unreachable!(),
                }
                next(cmd, trace.len() as u64, &clock)
            },
        );
        (result, clock.get().as_millis() as u64, trace)
    }

    #[test]
    fn peers_must_support_both_reads_and_the_requested_scale() {
        let mut hello = json!({"commands":["shot","tree"]});
        assert_eq!(requested_scale(&hello, 1), Ok(None));
        assert_eq!(requested_scale(&hello, 2).unwrap_err().0, "unsupported");
        hello["capture_scales"] = json!([1, 3, 4]);
        assert_eq!(requested_scale(&hello, 3), Ok(Some(3)));
        assert_eq!(requested_scale(&hello, 2).unwrap_err().0, "unsupported");
        for scale in [0, 4] {
            assert_eq!(
                requested_scale(&hello, scale).unwrap_err().0,
                "invalid_request"
            );
        }
        hello["capture_scales"] = json!([1, true]);
        assert_eq!(requested_scale(&hello, 1), Err(malformed()));
        for commands in [json!(["tree"]), json!(["shot"])] {
            assert_eq!(
                requested_scale(&json!({"commands":commands}), 1)
                    .unwrap_err()
                    .0,
                "unsupported"
            );
        }
    }

    #[test]
    fn a_changed_pixel_between_equal_endpoints_restarts_the_window() {
        let (image, elapsed, trace) = simulate(100, 6000, |cmd, n, _| {
            Ok(Some(reply(cmd, n, u8::from(n == 4))))
        });
        let image = image.unwrap();
        assert_eq!(elapsed, 200);
        assert_eq!(trace, "tststststst");
        assert_eq!(image.scale, 1);
        assert!(STANDARD.encode(&image.png) == reply("shot", 1, 0)["data"]);
        assert!(!format!("{image:?}").contains("137, 80, 78, 71"));
    }

    #[test]
    fn equal_png_dimensions_do_not_hide_surface_or_tree_changes() {
        for (field, value) in [
            ("revision", json!(9)),
            ("orientation", json!(3)),
            ("scale", json!(2)),
            ("width", json!(3.25)),
        ] {
            // Change only the shot, or both members of the second pair.
            for start in [3, 4] {
                let (image, elapsed, _) = simulate(100, 210, |cmd, n, _| {
                    let mut raw = reply(cmd, n, 0);
                    if (start..=4).contains(&n) {
                        raw["geometry"][field] = value.clone();
                    }
                    Ok(Some(raw))
                });
                assert!(image.is_ok());
                assert_eq!(elapsed, 200);
            }
        }
        for field in ["revision", "nodes"] {
            let (image, elapsed, _) = simulate(100, 210, |cmd, n, _| {
                let mut raw = reply(cmd, n, 0);
                if n == 3 {
                    raw[field] = if field == "nodes" {
                        json!([])
                    } else {
                        json!("b".repeat(64))
                    };
                }
                Ok(Some(raw))
            });
            assert!(image.is_ok());
            assert_eq!(elapsed, 200);
        }
    }

    #[test]
    fn incomplete_or_moving_trees_never_qualify_even_after_a_matching_shot() {
        for flag in ["partial", "scrolling", "transitioning"] {
            let (image, _, trace) = simulate(100, 120, |cmd, n, _| {
                let mut raw = reply(cmd, n, 0);
                raw[flag] = true.into();
                Ok(Some(raw))
            });
            assert_eq!(image.unwrap_err(), deadline());
            assert_eq!(trace, "ttt");
            let (image, elapsed, _) = simulate(100, 260, |cmd, n, _| {
                let mut raw = reply(cmd, n, 0);
                if n == 7 {
                    raw[flag] = true.into();
                }
                Ok(Some(raw))
            });
            assert!(image.is_ok());
            assert_eq!(elapsed, 250);
        }
        let (image, elapsed, _) =
            simulate(100, 210, |cmd, n, _| Ok((n != 4).then(|| reply(cmd, n, 0))));
        assert!(image.is_ok());
        assert_eq!(elapsed, 200);
    }

    #[test]
    fn slow_shots_and_late_confirmation_cannot_establish_stability() {
        for (quiet, timeout, error) in [
            (0, 100, "invalid_request"),
            (100, 0, "invalid_request"),
            (100, 100, "deadline"),
            (101, 100, "deadline"),
        ] {
            let (result, _, _) = simulate(quiet, timeout, |_, _, _| unreachable!());
            assert_eq!(result.unwrap_err().0, error);
        }
        for (slow, at, trace) in [(4, 119, "tsts"), (7, 120, "tststst")] {
            let (result, _, observed) = simulate(100, 120, |cmd, n, clock| {
                if n == slow {
                    clock.set(Duration::from_millis(at));
                }
                Ok(Some(reply(cmd, n, 0)))
            });
            assert_eq!(result.unwrap_err(), deadline());
            assert_eq!(observed, trace);
        }
    }

    #[test]
    fn broken_replayed_or_corrupt_responses_are_not_retried() {
        for (field, value) in [
            ("sequence", json!(1)),
            ("scale", json!(2)),
            ("sha256", json!("bad")),
        ] {
            let (image, _, trace) = simulate(100, 1000, |cmd, n, _| {
                let mut raw = reply(cmd, n, 0);
                if n == 2 {
                    raw[field] = value.clone();
                }
                Ok(Some(raw))
            });
            assert_eq!(image.unwrap_err(), malformed());
            assert_eq!(trace, "ts");
        }
        let (image, _, trace) =
            simulate(100, 1000, |_, _, _| Err(ClientError("disconnected".into())));
        assert_eq!(image.unwrap_err().0, "disconnected");
        assert_eq!(trace, "t");
    }
}
