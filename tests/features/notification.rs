use super::*;
use appsim::NotificationResult;
use std::collections::BTreeMap;

#[test]
#[ignore = "requires APPSIM_CLI and the Swift lifecycle fixture"]
fn offline_fetch_is_generation_bound_and_observed_separately_from_dispatch() {
    let mut run = Run::start(
        "lifecycle/Lifecycle.app",
        LaunchOptions {
            offline: Some(true),
            ..Default::default()
        },
    );
    run.wait(true);
    let mut driver = run.owner.connect(&run.target).unwrap();
    let watcher = run.owner.grant(&run.target, "observer").unwrap();
    let mut reader = watcher.connect(&run.target).unwrap();
    let initial = reader.notification_status().unwrap();
    assert!(initial.available);
    assert_eq!(initial.result, NotificationResult::Idle);
    let data = BTreeMap::from([("example".to_string(), "double".to_string())]);
    assert!(matches!(
        reader.background_notification(&watcher.reserve().unwrap(), &data),
        Err(e) if e.0 == "denied"
    ));
    let tree = driver.tree().unwrap();
    let (x, y) = center(&tree, "start");
    dispatched(driver.tap(&run.ticket(), &tree.geometry, x, y));
    await_label(&mut reader, "recording", "Ready");
    dispatched(driver.app_state(&run.ticket(), AppState::Background));
    let ticket = run.ticket();
    dispatched(driver.background_notification(&ticket, &data));
    assert!(matches!(
        driver.background_notification(&ticket, &data),
        Ok(Submission::Prior(op)) if op.state == OperationState::Complete
    ));
    let after = reader.notification_status().unwrap();
    assert_eq!(after.result, NotificationResult::NewData);
    assert_eq!(after.deliveries, 1);
    dispatched(driver.app_state(&run.ticket(), AppState::Foreground));
    await_label(&mut reader, "fetch", "D");
    drop(driver);
    drop(reader);
    run.restart(LaunchOptions::default());
    let mut next = run.owner.connect(&run.target).unwrap();
    assert_eq!(next.notification_status().unwrap(), initial);
    assert!(watcher.connect(&run.target).is_err());
    assert!(next.background_notification(&ticket, &data).is_err());
    assert_eq!(next.notification_status().unwrap(), initial);
}
