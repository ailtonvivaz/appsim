import SwiftUI

@main
struct InitialControlsApp: App {
    var body: some Scene {
        WindowGroup { InitialControls() }
    }
}

private struct InitialControls: View {
    @State private var low = 0.35
    @State private var high = 70.0
    @State private var active = true
    @State private var copies = 2
    @State private var custom = true

    var body: some View {
        NavigationStack {
            Form {
                Section("Levels") {
                    Slider(value: $low)
                        .accessibilityIdentifier("low")
                    Slider(value: $high, in: 10...90, step: 4)
                        .accessibilityIdentifier("high")
                    Slider(value: .constant(0))
                        .accessibilityIdentifier("empty")
                }
                Section("Options") {
                    Toggle("Sync", isOn: $active)
                        .accessibilityIdentifier("sync")
                    Stepper("Copies \(copies)", value: $copies, in: 1...5)
                        .accessibilityIdentifier("copies")
                    Button("Reset levels") {
                        low = 0.8
                        high = 30
                    }
                    .accessibilityIdentifier("reset")
                    Toggle("Custom", isOn: $custom)
                        .tint(Color(.sRGB, red: 1, green: 0, blue: 0))
                        .accessibilityIdentifier("custom")
                }
            }
            .navigationTitle("Initial controls")
        }
    }
}
