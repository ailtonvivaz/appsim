//! Test owners must keep their leases while a cold fixture is starting.
//! Interaction, recovery, shutdown and intentional owner loss use separate deadlines.
use appsim::{Client, Status, Target};
use std::thread;
use std::time::{Duration, Instant};

pub(super) fn wait(
    owner: &Client,
    target: &Target,
    reached: impl Fn(&Status) -> bool,
    mut renew_siblings: impl FnMut(),
) -> Status {
    const RENEW: Duration = Duration::from_secs(8);
    let deadline = Instant::now() + Duration::from_secs(120);
    let mut renew = Instant::now() + RENEW;
    loop {
        // A commit by the supervisor can exhaust the registry's short busy
        // budget. Retry only this read, within the existing launch deadline.
        let until = (Instant::now() + Duration::from_secs(2)).min(deadline);
        let mut reading = owner.status(target);
        while matches!(&reading, Err(error) if error.0 == "busy") {
            let remaining = until.saturating_duration_since(Instant::now());
            thread::sleep(Duration::from_millis(75).min(remaining));
            if Instant::now() >= until {
                break;
            }
            reading = owner.status(target);
        }
        let status = reading.unwrap();
        assert_ne!(
            status.stage, "exited",
            "fixture exited during startup: {status:?}"
        );
        assert!(
            Instant::now() < deadline,
            "fixture startup deadline: {status:?}"
        );
        if reached(&status) {
            return status;
        }
        if Instant::now() >= renew {
            owner.renew(target, &owner.reserve().unwrap()).unwrap();
            renew_siblings();
            renew = Instant::now() + RENEW;
        }
        thread::sleep(Duration::from_millis(50));
    }
}
