import SwiftUI

@main
struct LineRowsApp: App {
    var body: some Scene {
        WindowGroup { LineRows() }
    }
}

private struct LineRows: View {
    @State private var expanded = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("First line\nSecond line", systemImage: "map")
                        .accessibilityIdentifier("map")
                    Button("One line") { expanded.toggle() }
                        .accessibilityIdentifier("expand")
                } header: {
                    Text("First section")
                } footer: {
                    Text("First note")
                }

                Section {
                    Label(expanded ? "First line\nSecond line\nThird line" : "First line\nSecond line",
                          systemImage: "mic")
                        .accessibilityIdentifier("recording")
                    Label("First line\nSecond line", systemImage: "calendar")
                        .frame(height: 84)
                        .accessibilityIdentifier("fixed")
                } header: {
                    Text("Second section")
                } footer: {
                    Text("First note\nSecond note")
                }

                Section {
                    Label("First line\nSecond line", systemImage: "map")
                        .listRowInsets(.init(top: 17, leading: 20, bottom: 18, trailing: 20))
                        .accessibilityIdentifier("insets")
                } header: {
                    Text("Last group")
                } footer: {
                    Text("First note\nSecond note\nThird note")
                }
            }
            .navigationTitle("Messages")
        }
    }
}
