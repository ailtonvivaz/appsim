//! Stability of one observable target, independent of changes elsewhere.
use crate::{ClientError, Control, Geometry, Result, Tree, decode, malformed, wire};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

const STABLE: Duration = Duration::from_millis(100);
const POLL: Duration = Duration::from_millis(50);
const MAX_ID_UNITS: usize = 8192; // Native accessibility field limit, in UTF-16.

/// The observed center in logical points and the geometry from that same read.
/// A later [`Control::tap`] can still reject a stale geometry revision.
#[derive(Debug)]
pub struct ReadyTarget {
    pub x: f64,
    pub y: f64,
    pub geometry: Geometry,
}

impl Control {
    /// Observe one unique, enabled, uncovered element with a usable center.
    ///
    /// The element's role, frame and geometry must agree across complete
    /// observations spanning at least 100 ms. Missing or ambiguous matches,
    /// partial trees, screen transitions, a scrolling center and unavailable
    /// surfaces restart the interval.
    /// Other elements may keep changing. No ticket is reserved or input sent.
    ///
    /// Returns `deadline` if the element does not become ready in time.
    /// An in-flight read may take longer to drain under the transport's
    /// own timeout. A response completed after the deadline never qualifies.
    pub fn wait_for_target(&mut self, identifier: &str, timeout: Duration) -> Result<ReadyTarget> {
        let start = Instant::now();
        if !self.hello["commands"]
            .as_array()
            .is_some_and(|commands| commands.iter().any(|cmd| cmd == "tree"))
        {
            return Err(ClientError("unknown_command".into()));
        }
        // An identified group may share an ID with a leaf. Include groups
        // in the uniqueness check when the peer exposes that projection.
        let args = match self.hello.get("supports_tree_containers") {
            Some(Value::Bool(true)) => json!({"containers":true}),
            None | Some(Value::Bool(false)) => json!({}),
            _ => return Err(malformed()),
        };
        wait(
            identifier,
            timeout,
            || start.elapsed(),
            std::thread::sleep,
            |budget_ms| {
                let mut request = self
                    .client
                    .request(Some(&self.target), "tree", "", args.clone());
                request.v = 2;
                request.timeout_ms = budget_ms;
                match self.pipe.exchange(&request) {
                    // Only a fully correlated response permits another read.
                    Err(error)
                        if !self.pipe.closed
                            && matches!(
                                error.0.as_str(),
                                "busy" | "not_ready" | "no_surface" | "ui_stalled" | "deadline"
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

struct Candidate {
    role: String,
    frame: [f64; 4],
    target: ReadyTarget,
}

impl Candidate {
    fn same_layout(&self, other: &Self) -> bool {
        let a = &self.target.geometry;
        let b = &other.target.geometry;
        self.role == other.role
            && self.frame == other.frame
            && a.width == b.width
            && a.height == b.height
            && a.revision == b.revision
    }
}

fn candidate(tree: Tree, identifier: &str) -> Result<Option<Candidate>> {
    if tree.partial || tree.transitioning {
        return Ok(None);
    }
    let mut matches = tree.nodes.iter().filter(|node| node["id"] == identifier);
    let Some(node) = matches.next() else {
        return Ok(None);
    };
    if matches.next().is_some() || node["role"] == "container" {
        return Ok(None);
    }
    for key in ["disabled", "covered", "offscreen", "scrolling"] {
        match node.get(key) {
            Some(Value::Bool(true)) => return Ok(None),
            Some(Value::Bool(false)) | None => {}
            _ => return Err(malformed()),
        }
    }
    let frame @ [left, top, width, height]: [f64; 4] = decode(node["frame"].clone())?;
    let x = left + width / 2.0;
    let y = top + height / 2.0;
    if width <= 0.0 || height <= 0.0 || tree.geometry.check_point(x, y).is_err() {
        return Ok(None);
    }
    Ok(Some(Candidate {
        role: node["role"]
            .as_str()
            .filter(|role| !role.is_empty())
            .ok_or_else(malformed)?
            .to_owned(),
        frame,
        target: ReadyTarget {
            x,
            y,
            geometry: tree.geometry,
        },
    }))
}

fn wait(
    identifier: &str,
    timeout: Duration,
    elapsed: impl Fn() -> Duration,
    mut sleep: impl FnMut(Duration),
    mut read: impl FnMut(u64) -> Result<Option<Value>>,
) -> Result<ReadyTarget> {
    if identifier.is_empty()
        || identifier.encode_utf16().nth(MAX_ID_UNITS).is_some()
        || identifier.contains('\0')
        || timeout.is_zero()
    {
        return Err(ClientError("invalid_request".into()));
    }
    let mut first: Option<(Candidate, Duration)> = None;
    let mut sequence = 0;
    loop {
        let requested = elapsed();
        let budget = timeout.saturating_sub(requested).as_millis();
        if budget == 0 {
            break;
        }
        let current = match read(budget.min(u128::from(wire::MAX_TIMEOUT)) as u64)? {
            Some(reply) => {
                sequence = reply["sequence"]
                    .as_u64()
                    .filter(|&next| next > sequence)
                    .ok_or_else(malformed)?;
                candidate(Tree::parse(reply)?, identifier)?
            }
            None => None,
        };
        let observed = elapsed();
        if observed >= timeout {
            break;
        }
        let mut delay = POLL;
        match (current, &first) {
            (Some(next), Some((prior, since))) if next.same_layout(prior) => {
                // The second sample must *start* after the stability window.
                // Transport latency alone cannot establish a stationary target.
                if requested.saturating_sub(*since) >= STABLE && elapsed() < timeout {
                    return Ok(next.target);
                }
                delay = delay.min(STABLE.saturating_sub(observed.saturating_sub(*since)));
            }
            (next, _) => first = next.map(|item| (item, observed)),
        }
        sleep(delay.min(timeout.saturating_sub(elapsed())));
    }
    Err(ClientError("deadline".into()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn snapshot(sequence: u64) -> Value {
        json!({
            "sequence":sequence, "revision":format!("{sequence:064x}"), "partial":false,
            "geometry":{"width":393,"height":852,"revision":7},
            "nodes":[
                {"id":"action","role":"button","frame":[10,20,101,44]},
                {"id":"count","role":"text","label":sequence.to_string(),"frame":[sequence,0,10,10]}
            ]
        })
    }

    fn observe(
        timeout_ms: u64,
        mut sample: impl FnMut(u64) -> Option<Value>,
    ) -> (Result<ReadyTarget>, u64) {
        let elapsed = Cell::new(Duration::ZERO);
        let mut sequence = 0;
        let result = wait(
            "action",
            Duration::from_millis(timeout_ms),
            || elapsed.get(),
            |delay| elapsed.set(elapsed.get() + delay),
            |_| {
                sequence += 1;
                Ok(sample(sequence))
            },
        );
        (result, elapsed.get().as_millis() as u64)
    }

    #[test]
    fn ignores_changes_to_unrelated_text_position_scroll_and_tree_revision() {
        let (target, elapsed) = observe(101, |n| {
            let mut observation = snapshot(n);
            observation["scrolling"] = true.into();
            observation["nodes"][1]["scrolling"] = true.into();
            Some(observation)
        });
        let target = target.unwrap();
        assert_eq!(elapsed, 100);
        assert_eq!((target.x, target.y), (60.5, 42.0));
        assert_eq!(target.geometry.revision, 7);
        assert_eq!(
            (target.geometry.width, target.geometry.height),
            (393.0, 852.0)
        );
    }

    #[test]
    fn transition_restarts_the_window_even_when_nothing_moves() {
        let sample = |n: u64, active: bool| {
            let mut reply = snapshot(1);
            reply["sequence"] = n.into();
            if active {
                reply["transitioning"] = true.into();
                reply["revision"] = "b".repeat(64).into();
            }
            Some(reply)
        };
        let (result, elapsed) = observe(260, |n| sample(n, true));
        assert_eq!(result.unwrap_err().0, "deadline");
        assert_eq!(elapsed, 260);

        // The second and third reads see a presentation. Observations at
        // 150 and 250 ms must establish a fresh stability window.
        let (result, elapsed) = observe(251, |n| sample(n, matches!(n, 2 | 3)));
        assert!(result.is_ok());
        assert_eq!(elapsed, 250);
    }

    #[test]
    fn unavailable_or_changed_samples_restart_the_full_stability_window() {
        let mut duplicate = snapshot(2);
        duplicate["nodes"][1] = json!({"id":"action","role":"container","frame":[0,0,300,100]});
        let mut interruptions = vec![None, Some(duplicate)];
        for (pointer, value) in [
            ("/partial", json!(true)),
            ("/nodes/0/id", json!("other")),
            ("/nodes/1/id", json!("action")),
            ("/nodes/0/role", json!("container")),
            ("/nodes/0/role", json!("switch")),
            ("/nodes/0/frame", json!([11, 20, 101, 44])),
            // Different size but identical center.
            ("/nodes/0/frame", json!([11, 22, 99, 40])),
            ("/geometry/revision", json!(8)),
            ("/geometry/width", json!(394)),
            ("/geometry/height", json!(851)),
        ] {
            let mut observation = snapshot(2);
            *observation.pointer_mut(pointer).unwrap() = value;
            interruptions.push(Some(observation));
        }
        for flag in ["disabled", "offscreen", "covered", "scrolling"] {
            let mut observation = snapshot(2);
            observation["nodes"][0][flag] = true.into();
            if flag == "scrolling" {
                observation["scrolling"] = true.into();
            }
            interruptions.push(Some(observation));
        }
        for interruption in interruptions {
            let (target, elapsed) = observe(201, |n| {
                if n == 2 {
                    interruption.clone()
                } else {
                    Some(snapshot(n))
                }
            });
            assert!(target.is_ok());
            assert_eq!(elapsed, 200);
        }
    }

    #[test]
    fn rejects_empty_or_outside_centers_and_accepts_a_clipped_valid_center() {
        for frame in [
            [0, 0, 0, 20],
            [0, 0, 10, -1],
            [-11, 0, 20, 20],
            [0, -11, 20, 20],
            [383, 0, 20, 20],
            [0, 842, 20, 20],
        ] {
            let (result, elapsed) = observe(145, |n| {
                let mut reply = snapshot(n);
                reply["nodes"][0]["frame"] = json!(frame);
                Some(reply)
            });
            assert_eq!(result.unwrap_err().0, "deadline");
            assert_eq!(elapsed, 145);
        }
        let (result, _) = observe(150, |n| {
            let mut reply = snapshot(n);
            reply["nodes"][0]["frame"] = json!([-10, -10, 20, 20]);
            Some(reply)
        });
        let found = result.unwrap();
        assert_eq!((found.x, found.y), (0.0, 0.0));
    }

    #[test]
    fn malformed_flags_and_replayed_sequences_fail_closed() {
        for bad in [Value::Null, json!(0), json!("false")] {
            let (result, _) = observe(200, |n| {
                let mut reply = snapshot(n);
                reply["nodes"][0]["disabled"] = bad.clone();
                Some(reply)
            });
            assert_eq!(result.unwrap_err(), malformed());
        }
        let (result, _) = observe(200, |_| Some(snapshot(1)));
        assert_eq!(result.unwrap_err(), malformed());
        let (result, _) = observe(200, |n| {
            let mut reply = snapshot(n);
            reply["unchanged"] = true.into();
            Some(reply)
        });
        assert_eq!(result.unwrap_err(), malformed());
    }

    #[test]
    fn delayed_reads_consume_the_budget_and_cannot_prove_stability() {
        let elapsed = Cell::new(Duration::ZERO);
        let mut budgets = Vec::new();
        let result = wait(
            "action",
            Duration::from_millis(135),
            || elapsed.get(),
            |delay| elapsed.set(elapsed.get() + delay),
            |budget| {
                budgets.push(budget);
                elapsed.set(elapsed.get() + Duration::from_millis(20));
                Ok(Some(snapshot(budgets.len() as u64)))
            },
        );
        assert_eq!(result.unwrap_err().0, "deadline");
        assert_eq!(budgets, [135, 65, 15]);
    }

    #[test]
    fn late_second_response_requires_another_read_after_the_window() {
        let elapsed = Cell::new(Duration::ZERO);
        let mut reads = Vec::new();
        let result = wait(
            "action",
            Duration::from_millis(200),
            || elapsed.get(),
            |delay| elapsed.set(elapsed.get() + delay),
            |_| {
                reads.push(elapsed.get().as_millis());
                if reads.len() == 2 {
                    elapsed.set(Duration::from_millis(110));
                }
                Ok(Some(snapshot(reads.len() as u64)))
            },
        );
        assert!(result.is_ok());
        assert_eq!(reads, [0, 50, 110]);
    }

    #[test]
    fn invalid_arguments_do_not_read_and_transport_failures_do_not_retry() {
        for (id, timeout) in [
            ("", STABLE),
            ("action\0other", STABLE),
            (&"😀".repeat(MAX_ID_UNITS / 2 + 1), STABLE),
            ("action", Duration::ZERO),
        ] {
            let error = wait(
                id,
                timeout,
                || Duration::ZERO,
                |_| unreachable!(),
                |_| unreachable!(),
            );
            assert_eq!(error.unwrap_err().0, "invalid_request");
        }
        let result = wait(
            "action",
            Duration::from_secs(20),
            || Duration::ZERO,
            |_| unreachable!(),
            |budget| {
                assert_eq!(budget, wire::MAX_TIMEOUT);
                Err(ClientError("disconnected".into()))
            },
        );
        assert_eq!(result.unwrap_err().0, "disconnected");
    }
}
