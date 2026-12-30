import SwiftUI

@main
struct HeartbeatApp: App {
    var body: some Scene {
        WindowGroup { HeartbeatScreen() }
    }
}

private struct HeartbeatScreen: View {
    private enum Intent { case idle, started, stopped }

    @Environment(\.scenePhase) private var phase
    @State private var intent = Intent.idle
    @State private var count = 0
    @State private var lastTick: Date?
    @State private var starts = 0
    @State private var reference = 0

    private var running: Bool { intent == .started && phase == .active }

    private var state: String {
        switch intent {
        case .idle: return "idle"
        case .started: return running ? "running" : "paused"
        case .stopped: return "stopped"
        }
    }

    private func readout(_ title: String, _ key: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
                .monospacedDigit()
                .accessibilityIdentifier("heartbeat." + key)
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            Text("Heartbeat").font(.title)
            readout("Scene", "phase", String(describing: phase))
            readout("State", "state", state)
            readout("Ticks", "count", String(count))
            readout("Last tick", "last-tick", lastTick?.ISO8601Format() ?? "none")
            readout("Timer starts", "starts", String(starts))
            readout("Reference clock", "reference", String(reference))
            HStack(spacing: 12) {
                Button("Start") { intent = .started }
                    .accessibilityIdentifier("heartbeat.start")
                    .disabled(intent == .started)
                Button("Stop") { intent = .stopped }
                    .accessibilityIdentifier("heartbeat.stop")
                    .disabled(intent != .started)
                Button("Reset") {
                    intent = .idle
                    count = 0
                    lastTick = nil
                    starts = 0
                }
                .accessibilityIdentifier("heartbeat.reset")
            }
            .buttonStyle(.bordered)
        }
        .padding()
        // An independent clock keeps advancing in this live process. The
        // app alone decides whether its heartbeat should run.
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                reference += 1
            }
        }
        .task(id: running) {
            guard running else { return }
            starts += 1
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                count += 1
                lastTick = .now
            }
        }
    }
}
