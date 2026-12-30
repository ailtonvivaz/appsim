import SwiftUI

@main
struct OverlapApp: App {
    var body: some Scene {
        WindowGroup { OverlapScreen() }
    }
}

private struct OverlapScreen: View {
    @State private var visible = true
    @State private var recipient = "none"
    @State private var location = "none"
    @State private var taps = 0
    @State private var changes = 0

    private func tile(_ name: String, color: Color) -> some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(color)
            .frame(width: 184, height: 108)
            .overlay(alignment: .topLeading) {
                Text(verbatim: name).font(.headline).foregroundStyle(.white).padding()
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(coordinateSpace: .named("board")).onEnded { event in
                recipient = name
                location = "\(Int(event.location.x.rounded())),\(Int(event.location.y.rounded()))"
                taps += 1
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("overlap." + name)
    }

    private func readout(_ title: String, _ key: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value).monospacedDigit().accessibilityIdentifier("overlap." + key)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    ZStack(alignment: .topLeading) {
                        tile("Ink", color: .indigo)
                        if visible {
                            tile("Clay", color: Color(red: 0.70, green: 0.28, blue: 0.16))
                                .offset(x: 86, y: 56)
                        }
                    }
                    // Keep the board and button fixed as the front tile disappears.
                    .frame(width: 270, height: 164, alignment: .topLeading)
                    .coordinateSpace(name: "board")

                    Button(visible ? "Remove Clay" : "Restore Clay") {
                        visible.toggle()
                        changes += 1
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("overlap.switch")

                    readout("Last tile", "recipient", recipient)
                    readout("Board point", "point", location)
                    readout("Tile taps", "taps", String(taps))
                    readout("Layer changes", "changes", String(changes))
                }
                .frame(width: 270)
                .padding(.top, 30)
                .frame(maxWidth: .infinity, minHeight: 900, alignment: .top)
            }
            .navigationTitle("Two tiles")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
