//! Exercise the SDK as an independent consumer of a packaged engine.
use super::{LaunchOptions, Run, Submission, dispatched};
use appsim::{
    BiometricSensor, ConsoleLevel, ExitAssessment, ToolOptions, metro, regional_clock::ClockSetting,
};
use std::net::TcpListener;

#[test]
#[ignore = "requires APPSIM_CLI and the normal counter fixture"]
fn typed_tools_follow_the_generation_and_do_not_bypass_roles() {
    let local = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = local.local_addr().unwrap().port();
    let tools = ToolOptions {
        synthetic_biometrics: true,
        synthetic_notifications: true,
        synthetic_bluetooth: true,
        simulated_clock: true,
        synthetic_motion: true,
        capture_audio: true,
        sample_libraries: true,
        inspect_data: true,
        diagnostics: true,
        capture_network: true,
        metro_port: Some(port),
        loopback_proxy: false,
    };
    let mut run = Run::start(
        "normal/Counter.app",
        LaunchOptions {
            tools,
            offline: Some(true),
            loopback_port: Some(port),
            ..Default::default()
        },
    );
    assert_eq!(run.wait(true).tools, tools);
    let peer = run.owner.grant(&run.target, "observer").unwrap();
    assert_eq!(
        peer.connect(&run.target)
            .unwrap()
            .diagnostics()
            .unwrap_err()
            .0,
        "denied"
    );
    assert_eq!(peer.diagnostic_report(&run.target).unwrap_err().0, "denied");
    assert!(peer.data_sources(&run.target).is_err());
    {
        let mut ui = run.owner.connect(&run.target).unwrap();
        assert_eq!(ToolOptions::from_fields(&ui.hello), Ok(tools));
        let endpoint = metro::negotiated(&ui.hello).unwrap().unwrap();
        assert_eq!(endpoint.port, port);
        assert!(!endpoint.app_id.is_empty());
        assert!(!ui.metro().unwrap().can_reload);
        assert!(ui.network_flows(0, 1).unwrap().entries.is_empty());
        assert!(ui.audio_samples(0, 1).unwrap().packets.is_empty());
        ui.audio_output().unwrap();
        ui.diagnostics().unwrap();
        ui.diagnostic_logs(0, 1, ConsoleLevel::Debug).unwrap();
        ui.user_notifications().unwrap();
        assert!(ui.motion().unwrap().acceleration.is_none());
        assert_eq!(ui.sample_libraries().unwrap().contacts, 0);
        dispatched(ui.biometric_enrollment(&run.ticket(), BiometricSensor::FaceId, true));
        assert!(ui.biometrics().unwrap().enrolled);
        dispatched(ui.set_bluetooth(&run.ticket(), None, Some(42)));
        assert_eq!(ui.bluetooth().unwrap().battery, 42);
        let ticket = run.ticket();
        let set = Some(ClockSetting::Fixed { unix_ms: 0 });
        dispatched(ui.set_regional_clock(&ticket, set, Some("UTC")));
        assert_eq!(ui.regional_clock().unwrap().unix_ms, 0);
        assert_eq!(
            ui.surface()
                .unwrap()
                .visual
                .unwrap()
                .status_bar_time
                .as_deref(),
            Some("00:00")
        );
        assert!(matches!(
            ui.set_regional_clock(&ticket, set, Some("UTC")).unwrap(),
            Submission::Prior(_)
        ));
    }
    run.owner.data_sources(&run.target).unwrap();
    assert_eq!(
        run.owner.diagnostic_report(&run.target).unwrap().assessment,
        ExitAssessment::Pending
    );
    let status = run.restart(LaunchOptions::default());
    assert!(status.tools.is_empty());
    let mut ui = run.owner.connect(&run.target).unwrap();
    assert_eq!(ui.biometrics().unwrap_err().0, "unsupported");
    assert!(
        ui.surface()
            .unwrap()
            .visual
            .unwrap()
            .status_bar_time
            .is_none()
    );
}
