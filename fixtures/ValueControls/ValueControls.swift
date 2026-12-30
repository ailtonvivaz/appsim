import SwiftUI

private enum Page: String, CaseIterable {
    case levels, units, choice, all, dial, month, dates, fields, styles, editor, row, search, filter

    var title: String {
        switch self {
        case .levels: "Monitor and gain"
        case .units: "Track count"
        case .choice: "Channel selectors"
        case .dial: "Session time"
        case .month: "Session day"
        case .dates: "Both date controls"
        case .fields: "Studio fields"
        case .styles: "Mix actions"
        case .editor: "Fields and actions"
        case .row: "Track gestures"
        case .search: "Find tracks"
        case .filter: "Gestures and search"
        case .all: "Complete studio"
        }
    }

    func includes(_ component: Page) -> Bool {
        switch self {
        case .all: true
        case .dates: component == .dial || component == .month
        case .editor: component == .fields || component == .styles
        case .filter: component == .row || component == .search
        default: self == component
        }
    }
}

@main
struct ValueControlsApp: App {
    @State private var path: [Page] = []

    var body: some Scene {
        WindowGroup {
            TabView {
                Tab("Studio", systemImage: "music.note") {
                    NavigationStack(path: $path) {
                        List(Page.allCases, id: \.self) { page in
                            Button(page.title) { path.append(page) }
                                .accessibilityIdentifier("go." + page.rawValue)
                        }
                        .navigationTitle("Studio controls")
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationDestination(for: Page.self) { Studio(page: $0) }
                    }
                }
                Tab("Session", systemImage: "clock") {
                    Text("New session")
                        .accessibilityIdentifier("session.title")
                }
            }
        }
    }
}

private struct Studio: View {
    let page: Page
    private let tracks = ["Bass", "Keys", "Drums"]
    @State private var monitoring = false
    @State private var gain = 65.0
    @State private var units = 3
    @State private var track = "Keys"
    @State private var session = Date(timeIntervalSince1970: 1_897_194_600)
    @State private var name = ""
    @State private var code = ""
    @State private var last = "Idle"
    @State private var query = ""
    @State private var pinned = false

    var body: some View {
        Group {
            if page.includes(.search) {
                panel.searchable(text: $query, prompt: "Find a track")
            } else {
                panel
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var panel: some View {
        Form {
            if page.includes(.levels) {
                Section("Mixer") {
                    Toggle("Monitor", isOn: $monitoring).accessibilityIdentifier("monitor")
                    Slider(value: $gain, in: 0...100, step: 1) { Text("Gain") }
                        .accessibilityIdentifier("gain")
                    Text(verbatim: "\(monitoring ? "On" : "Off") \(Int(gain))")
                        .accessibilityIdentifier("mix")
                }
            }
            if page.includes(.units) {
                Stepper("Tracks \(units)", value: $units, in: 1...16)
                    .accessibilityIdentifier("units")
                Text(verbatim: String(units)).accessibilityIdentifier("tracks")
            }
            if page.includes(.choice) {
                Section("Channel") {
                    selector.pickerStyle(.segmented).accessibilityIdentifier("strip")
                    selector.pickerStyle(.wheel).accessibilityIdentifier("drum")
                    Text(verbatim: track).accessibilityIdentifier("channel")
                }
            }
            if page.includes(.fields) {
                Section("Studio") {
                    TextField("Room", text: $name).accessibilityIdentifier("room")
                    SecureField("Cue code", text: $code).accessibilityIdentifier("cue")
                    Text(verbatim: "\(name.count) / \(code.count)").accessibilityIdentifier("lengths")
                }
            }
            if page.includes(.styles) {
                Section("Playback") {
                    HStack {
                        Button("Arm") { last = "Armed" }.buttonStyle(.bordered)
                            .accessibilityIdentifier("arm")
                        Button("Play") { last = "Playing" }.buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("play")
                        Button("Stop") { last = "Stopped" }.buttonStyle(.glass)
                            .accessibilityIdentifier("stop")
                    }
                    Text(verbatim: last).accessibilityIdentifier("transport")
                }
            }
            if page.includes(.row) {
                Text(pinned ? "Pinned take" : "Recent take")
                    .swipeActions {
                        Button(pinned ? "Unpin" : "Pin") { pinned.toggle() }
                            .accessibilityIdentifier("pin")
                    }
                    .accessibilityIdentifier("take")
            }
            if page.includes(.search) {
                ForEach(tracks.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) },
                        id: \.self) { item in
                    Text(verbatim: item).accessibilityIdentifier("find." + item)
                }
            }
            if page.includes(.dial) {
                DatePicker("Starts", selection: $session)
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .accessibilityIdentifier("dial")
            }
            if page.includes(.month) {
                DatePicker("Recording day", selection: $session, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .accessibilityIdentifier("month")
            }
            if page.includes(.dial) || page.includes(.month) {
                Text(verbatim: session.ISO8601Format()).accessibilityIdentifier("session")
            }
        }
    }

    private var selector: some View {
        Picker("Instrument", selection: $track) {
            ForEach(tracks, id: \.self) { item in Text(verbatim: item).tag(item) }
        }
    }
}
