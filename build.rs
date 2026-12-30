use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    if env::var_os("CARGO_FEATURE_ENGINE").is_none() {
        return;
    }
    assert_eq!(
        env::var("TARGET").unwrap(),
        "aarch64-apple-darwin",
        "The appsim engine requires an Apple silicon Mac. Use --no-default-features for the SDK."
    );
    println!("cargo:rerun-if-changed=native");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let sdk = Command::new("xcrun")
        .args(["--sdk", "macosx", "--show-sdk-path"])
        .output()
        .expect("locate macOS SDK");
    assert!(sdk.status.success(), "macOS SDK unavailable");
    let sdk = String::from_utf8(sdk.stdout).unwrap();
    let sdk = sdk.trim();
    let native_hooks = (env::var_os("CARGO_FEATURE_TEST_HOOKS").is_some()
        && env::var("PROFILE").as_deref() == Ok("debug"))
    .then_some("-DAPPSIM_TEST_HOOKS=1");
    let mut agent = Command::new("xcrun");
    agent
        .args([
            "--sdk",
            "macosx",
            "clang",
            "-dynamiclib",
            "-fobjc-arc",
            "-Wl,-install_name,@rpath/appsim-agent.dylib",
            "-target",
            "arm64-apple-ios26.0-macabi",
            "-isysroot",
            sdk,
            "-iframework",
        ])
        .arg(format!("{sdk}/System/iOSSupport/System/Library/Frameworks"))
        .args([
            "-include",
            "sys/stat.h",
            "-Wno-deprecated-declarations",
            "-Wno-unused-value",
            "-lAccessibility",
            "-Wl,-U,_$s7SwiftUI17isLinkedOnOrAfterySbAA9SemanticsVF",
            "-Wl,-U,_$s7SwiftUI9SemanticsV2v7ACvgZ",
        ]);
    for framework in [
        "UIKit",
        "Foundation",
        "CoreGraphics",
        "Security",
        "IOKit",
        "WebKit",
        "CoreLocation",
        "QuartzCore",
        "CoreText",
        "CoreVideo",
        "CoreMedia",
        "AVFoundation",
        "AVFAudio",
        "Speech",
        "CoreImage",
        "ImageIO",
        "IOSurface",
        "UniformTypeIdentifiers",
        "LocalAuthentication",
        "CoreMotion",
        "Contacts",
        "EventKit",
        "Photos",
        "CoreBluetooth",
        "UserNotifications",
    ] {
        agent.args(["-framework", framework]);
    }

    // Compile only the engine adapters, in constructor order. In particular,
    // the private control channel must own the parent guard before UIKit starts.
    agent
        .args(native_hooks)
        .arg("-Inative")
        .args([
            "native/control.m",
            "native/home.m",
            "native/app_rate.m",
            "native/console.m",
            "native/announcements.m",
            "native/window_access.m",
            "native/phone_alerts.m",
            "native/phone_colors.m",
            "native/phone_symbols.m",
            "native/phone_labels.m",
            "native/phone_rows.m",
            "native/phone_actions.m",
            "native/media_capture.m",
            "native/camera_source.m",
            "native/camera_session.m",
            "native/microphone_wave.m",
            "native/microphone_session.m",
            "native/appearance.m",
            "native/context_menu.m",
            "native/phone_profile.m",
            "native/preferences.m",
            "native/presentation.m",
            "native/phone_sheets.m",
            "native/display_scale.m",
            "native/display_accessibility.m",
            "native/share_sheet.m",
            "native/permission_adapters.m",
            "native/tool_options.m",
            "native/biometrics.m",
            "native/regional_clock.m",
            "native/motion.m",
            "native/bluetooth.m",
            "native/user_notifications.m",
            "native/sample_libraries.m",
            "native/diagnostics.m",
            "native/network_flows.m",
            "native/audio_output.m",
            "native/metro.m",
            "native/media_stream.m",
            "native/contact_events.m",
            "native/keyboard_layout.m",
            "native/permission_prompt.m",
            "native/prompt_locale.m",
            "native/key_hold.m",
            "native/phone_key.m",
            "native/phone_keyboard.m",
            "native/text_edit.m",
            "native/text_selection.m",
            "native/lifecycle.m",
            "native/location.m",
            "native/process_environment.m",
            "native/state_file.m",
            "native/keychain.m",
            "native/permission_store.m",
            "native/permission_requests.m",
            "native/initial_url.m",
            "native/accessibility.m",
            "native/network_observer.m",
            "native/phone_fidelity.m",
            "native/interaction.m",
            "native/simulation.m",
            "native/web_snapshot.m",
            "native/web_policy.m",
        ])
        .arg("-o")
        .arg(out.join("agent.dylib"));
    assert!(agent.status().unwrap().success(), "build the native agent");
    let launcher = Command::new("xcrun")
        .args(["--sdk", "macosx", "clang"])
        .args(native_hooks)
        .args([
            "-arch",
            "arm64",
            "-Wall",
            "-Werror",
            "native/launch.c",
            "-o",
        ])
        .arg(out.join("launcher"))
        .status()
        .unwrap();
    assert!(launcher.success(), "build the gated launcher");
}
