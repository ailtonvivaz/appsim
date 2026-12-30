//! Interrupt preparation and replace the inspected build at its original path.
//! All changes to fixture inputs are confined to disposable copies.
use super::recovery::{observe, reconcile_until_closed};
use super::*;

fn copy_bundle(source: &Path, destination: &Path) {
    fs::create_dir(destination).unwrap();
    for entry in fs::read_dir(source).unwrap() {
        let entry = entry.unwrap();
        let kind = entry.file_type().unwrap();
        let path = destination.join(entry.file_name());
        if kind.is_dir() {
            copy_bundle(&entry.path(), &path);
        } else {
            assert!(kind.is_file(), "unexpected fixture entry");
            fs::copy(entry.path(), path).unwrap();
        }
    }
}

fn increment(client: &Client, ui: &mut appsim::Control) {
    let tree = ui.tree().unwrap();
    assert_eq!(counter(&tree), "0");
    let (x, y) = center(&tree, "increment");
    ui.tap(&client.reserve().unwrap(), &tree.geometry, x, y)
        .unwrap();
    assert_eq!(counter(&ui.tree().unwrap()), "1");
}

fn dispose_and_verify(root: &Path, run: Managed<'_>) {
    let target = run.1.clone();
    drop(run);
    let status = Command::new(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/paused/disposal_observer.py"),
    )
    .env("APPSIM_RUST_ROOT", root.join("private-state"))
    .args(["verify", &target.instance, &target.generation])
    .stdin(Stdio::null())
    .status()
    .unwrap();
    assert!(status.success(), "preparation residue after disposal");
}

#[test]
#[ignore = "requires the debug engine with test-hooks and a Python test observer"]
fn interrupted_preparation_cannot_publish_or_reuse_a_partial_build() {
    let root = tempfile::tempdir().unwrap();
    let other = client(root.path());
    let sibling = start(&other, "sibling");
    wait(&other, &sibling.1, true);
    let mut independent = other.connect(&sibling.1).unwrap();
    increment(&other, &mut independent);

    let secret = credential();
    let fresh = || {
        Client::new(std::env::var_os("APPSIM_CLI").unwrap(), secret.clone())
            .with_root(root.path().join("private-state"))
    };
    let owner = fresh();
    let original = owner.inspect(&app("inert")).unwrap();
    let replacement = owner.inspect(&app("swift-uikit")).unwrap();
    assert_eq!(original.bundle, replacement.bundle);
    assert_ne!(original.build, replacement.build);

    for (point, reason) in [
        ("copying", "supervisor_lost"),
        ("signing", "parent_lost"),
        ("copying", "build_changed"),
    ] {
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let work = tempfile::tempdir_in(root.path()).unwrap();
        let source = work.path().join("Counter.app");
        let previous = work.path().join("previous.app");
        let next = work.path().join("next.app");
        copy_bundle(&app("inert"), &source);
        copy_bundle(&app("swift-uikit"), &next);
        let swap = || {
            fs::rename(&source, &previous).unwrap();
            fs::rename(&next, &source).unwrap();
        };
        let inspected = owner.inspect(&source).unwrap();
        assert_eq!(inspected.build, original.build);
        let launch = owner.reserve().unwrap();
        let gate = Barrier::new(root.path(), point);
        // Drop the barrier before the managed target on unwinding.
        let (run, gate) = (
            Managed(
                &owner,
                owner
                    .launch(&source, &inspected.build, "interrupted", &launch)
                    .unwrap(),
            ),
            gate,
        );
        gate.reached();
        assert_eq!(owner.status(&run.1).unwrap().stage, "preparing");
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        // The copying pause precedes the first read. In the third case let
        // staging finish with the replacement and require a manifest mismatch.
        let during_copy = reason == "build_changed";
        if during_copy {
            observe(root.path(), &run, point, "check-copy");
            swap();
        } else {
            observe(root.path(), &run, point, "interrupt");
        }
        drop(gate);

        let recovery = fresh();
        let stopped = reconcile_until_closed(&recovery, &run.1);
        assert_eq!(stopped.target, run.1);
        assert_eq!(stopped.build, inspected.build);
        assert_eq!(stopped.reason.as_deref(), Some(reason));
        assert_eq!(stopped.last_stage.as_deref(), Some("preparing"));
        assert!(stopped.spawned_ms.is_none() && stopped.interactive_ms.is_none());
        assert_eq!(stopped.storage, "retained");
        observe(root.path(), &run, point, "check-exit");
        if !during_copy {
            swap();
        }
        assert_eq!(recovery.inspect(&previous).unwrap().build, original.build);
        let inspected = recovery.inspect(&source).unwrap();
        assert_eq!(inspected.build, replacement.build);
        // A duplicate still identifies the original attempt. Its retained
        // data cannot be attached to a different build by relaunching.
        assert_eq!(
            recovery
                .launch(&source, &original.build, "interrupted", &launch)
                .unwrap(),
            run.1
        );
        let stale = recovery.reserve().unwrap();
        assert_eq!(
            recovery
                .relaunch(&run.1, &source, &inspected.build, &stale)
                .unwrap_err()
                .0,
            "build_changed"
        );
        assert_eq!(
            recovery.cancel(&stale).unwrap().state,
            OperationState::Canceled
        );

        // Keep the failed attempt's storage in place until the new app has
        // demonstrated the increment that the inert fixture cannot perform.
        other.renew(&sibling.1, &other.reserve().unwrap()).unwrap();
        let retry = Managed(
            &recovery,
            recovery
                .launch(
                    &source,
                    &inspected.build,
                    "replacement",
                    &recovery.reserve().unwrap(),
                )
                .unwrap(),
        );
        assert_ne!(retry.1.instance, run.1.instance);
        assert_ne!(retry.1.generation, run.1.generation);
        assert_eq!(wait(&recovery, &retry.1, true).build, inspected.build);
        let mut live = recovery.connect(&retry.1).unwrap();
        assert_eq!(live.hello["build"], inspected.build);
        increment(&recovery, &mut live);
        dispose_and_verify(root.path(), run);
        assert_eq!(counter(&live.tree().unwrap()), "1");
        drop(live);
        dispose_and_verify(root.path(), retry);
        assert_eq!(recovery.inspect(&source).unwrap().build, replacement.build);
        assert_eq!(recovery.inspect(&previous).unwrap().build, original.build);
        assert_eq!(counter(&independent.tree().unwrap()), "1");
        assert_eq!(other.status(&sibling.1).unwrap().health, "interactive");
    }
}
