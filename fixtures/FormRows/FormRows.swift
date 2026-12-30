import SwiftUI

@main
struct FormRowsApp: App {
    var body: some Scene {
        WindowGroup { FormRows() }
    }
}

private struct FormRows: View {
    @State private var enabled = true
    @State private var count = 2
    @State private var separate = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Settings") {
                    Toggle("Sync", isOn: $enabled)
                        .accessibilityIdentifier("sync")
                    Stepper("Copies \(count)", value: $count, in: 1...5)
                        .accessibilityIdentifier("copies")
                    Toggle(isOn: $enabled) {
                        Label("Events", systemImage: "calendar")
                    }
                    .accessibilityIdentifier("events")
                    Toggle("First line\nSecond line", isOn: $enabled)
                        .accessibilityIdentifier("wrapped")
                }

                Section("Layout") {
                    Toggle("Extra space", isOn: $enabled)
                        .listRowInsets(EdgeInsets(top: 20, leading: 20, bottom: 20, trailing: 20))
                        .accessibilityIdentifier("padded")
                    Toggle("Fixed height", isOn: $enabled)
                        .frame(height: 38)
                        .accessibilityIdentifier("fixed")
                    Toggle("Minimum height", isOn: $enabled)
                        .frame(minHeight: 32)
                        .accessibilityIdentifier("minimum")
                    HStack {
                        Text("Manual layout").accessibilityIdentifier("standalone")
                        Spacer()
                        Toggle("Separate", isOn: $separate)
                            .labelsHidden()
                            .accessibilityIdentifier("separate")
                    }
                    Toggle("Fixed control", isOn: $enabled)
                        .frame(height: 28)
                        .accessibilityIdentifier("exact")
                }
            }
            .navigationTitle("Preferences")
        }
    }
}
