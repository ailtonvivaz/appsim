import Foundation

enum ScreenOrientation: String, CaseIterable {
    case portrait, landscape

    static func supported(by hello: JSON) -> Set<Self> {
        // Only absence means a legacy engine. With a list, allow known
        // values only. A malformed field leaves other controls usable.
        guard let raw = hello["orientations"] else { return Set(allCases) }
        return Set((raw as? [String] ?? []).compactMap(Self.init(rawValue:)))
    }
}

enum ScreenRotation: Equatable {
    case turn(ScreenOrientation)
    case fixed(ScreenOrientation)
    case unavailable

    init(on surface: Geometry, supported: Set<ScreenOrientation>) {
        let target: ScreenOrientation = surface.size.width < surface.size.height ? .landscape : .portrait
        if supported.contains(target) {
            self = .turn(target)
        } else if let only = supported.first {
            self = .fixed(only)
        } else {
            self = .unavailable
        }
    }

    var title: String {
        guard case .fixed(let only) = self else { return "Rotate Screen" }
        return "Rotate Screen (\(only.rawValue.capitalized) Only)"
    }

    var enabled: Bool {
        if case .turn = self { return true }
        return false
    }

    func control(canDrive: Bool, commands: Set<String>) -> Self {
        if enabled && (!canDrive || !commands.contains("rotate")) { return .unavailable }
        return self
    }

    var help: String {
        switch self {
        case .fixed(let only): return "This app supports \(only.rawValue) only."
        case .turn(let target): return "Rotate screen to \(target.rawValue) (⌘R)"
        case .unavailable: return "Screen rotation unavailable."
        }
    }

    func permits(_ action: Action) -> Bool {
        // A trackpad rotation is a multi_touch gesture inside the app.
        guard action.name == "rotate" else { return true }
        guard case .turn(let target) = self else { return false }
        return action.args["orientation"] as? String == target.rawValue
    }
}

enum DeviceSetting: String, CaseIterable {
    case appearance
    case textSize = "text_size"
    case appState = "app_state"

    var reading: DeviceReading { self == .appState ? .lifecycle : .look }

    var title: String {
        switch self {
        case .appearance: return "Appearance"
        case .textSize: return "Text Size"
        case .appState: return "Simulated App State"
        }
    }

    var choices: [DeviceChoice] {
        let options: [(String, String)]
        switch self {
        case .appearance:
            options = [("system", "Follow System"), ("light", "Light"), ("dark", "Dark")]
        case .textSize:
            options = [
                ("XS", "Extra Small"), ("S", "Small"), ("M", "Medium"), ("L", "Large (Default)"),
                ("XL", "Extra Large"), ("XXL", "Extra Extra Large"), ("XXXL", "Extra Extra Extra Large"),
                ("AccessibilityM", "Accessibility Medium"), ("AccessibilityL", "Accessibility Large"),
                ("AccessibilityXL", "Accessibility Extra Large"),
                ("AccessibilityXXL", "Accessibility Extra Extra Large"),
                ("AccessibilityXXXL", "Accessibility Extra Extra Extra Large")
            ]
        case .appState:
            options = [("foreground", "Foreground"), ("background", "Background")]
        }
        return options.map { DeviceChoice(setting: self, value: $0.0, title: $0.1) }
    }
}

struct DeviceChoice {
    let setting: DeviceSetting
    let value: String
    let title: String

    func action(on surface: Geometry) -> Action {
        Action(setting.rawValue, ["value": value], surface)
    }
}

enum DeviceReading: String, CaseIterable {
    case look, lifecycle

    // Accept only known values. The effective appearance cannot tell us
    // whether the app is following the system or using an explicit override.
    func parse(_ reply: JSON, on geometry: Geometry) -> [DeviceSetting: String] {
        guard (try? Geometry(reply)) == geometry else { return [:] }
        var observed: [DeviceSetting: String] = [:]
        switch self {
        case .look:
            if let style = reply["style"] as? String, ["light", "dark"].contains(style) {
                observed[.appearance] = style
            }
            if let text = reply["text"] as? String {
                observed[.textSize] = DeviceSetting.textSize.choices.first {
                    "UICTContentSizeCategory" + $0.value == text
                }?.value
            }
        case .lifecycle:
            if boolean(reply["simulated"]) == true, boolean(reply["processSuspended"]) == false,
               let state = reply["state"] as? String, ["foreground", "background"].contains(state) {
                observed[.appState] = state
            }
        }
        return observed
    }
}

// An absent flag can indicate an older engine. A malformed one cannot.
enum LocationFlag: Equatable {
    case on, off, missing, invalid

    init(_ field: Any?) {
        if let value = boolean(field) { self = value ? .on : .off }
        else { self = field == nil ? .missing : .invalid }
    }
}

struct SimulatedCoordinates: Equatable {
    let latitude: Double
    let longitude: Double

    static func component(_ text: String, limit: Double) -> Double? {
        let decimal = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        guard decimal.range(of: #"\A[+-]?(?:[0-9]+(?:[.,][0-9]+)?|[.,][0-9]+)\z"#,
                            options: .regularExpression) != nil,
              let value = Double(decimal.replacingOccurrences(of: ",", with: ".")),
              value.isFinite, abs(value) <= limit else { return nil }
        return value
    }

    init?(_ latitude: String, _ longitude: String) {
        guard let lat = Self.component(latitude, limit: 90),
              let lon = Self.component(longitude, limit: 180) else { return nil }
        self.latitude = lat
        self.longitude = lon
    }

    func action(on surface: Geometry) -> Action {
        Action("location", ["lat": latitude, "lon": longitude], surface)
    }
}

// Permissions and service availability share one observation. A pending
// coordinate submission only needs an identity, never a copy of the fix.
enum SimulationChange: Equatable {
    case permission(PermissionChoice)
    case services(Bool)
    case coordinates

    func permitsLocation(_ report: PermissionReport?, support: LocationFlag) -> Bool {
        let state = report?.locationServices ?? .missing
        switch self {
        case .services(let enabled):
            return support == .on && state == (enabled ? .off : .on)
                && (enabled || report?.waiting.contains(.location) == false)
        case .coordinates:
            // A legacy engine can accept fixes without exposing a switch.
            return support != .invalid && (state == .on || (support != .on && state == .missing))
        case .permission: return false
        }
    }
}

// Owned by the main thread. A selection only invalidates observations. It
// never sets a checkmark. One look covers appearance, size and both preference groups.
struct DeviceState {
    struct Batch {
        let id = UUID()
        let readings: Set<DeviceReading>
        let readsPermissions: Bool
    }

    private(set) var observed: [DeviceSetting: String] = [:]
    private var pending: [DeviceSetting: UUID] = [:]
    private(set) var preferences: [DevicePreference: PreferenceStatus] = [:]
    private var preferenceWrites: [DevicePreference: UUID] = [:]
    var readingPreferences: Bool { queued.contains(.look) || active?.readings.contains(.look) == true }
    private var queued = Set<DeviceReading>()
    private var active: Batch?
    private(set) var permissions: PermissionReport?
    private(set) var changing: SimulationChange?
    var changingPermission: PermissionChoice? {
        if case .permission(let choice) = changing { return choice }
        return nil
    }
    private var permissionWrite: UUID?
    private var permissionsQueued = false
    var readingPermissions: Bool { permissionsQueued || active?.readsPermissions == true }

    // A prompt or trait update can change the selected window before its
    // write replies. Keep those locks across changes in the same stream.
    mutating func changeSurface() {
        observed.removeAll()
        preferences.removeAll()
        pending.removeAll()
        queued.removeAll()
        active = nil
        permissions = nil
        permissionsQueued = false
    }

    func available(_ choice: PermissionChoice, commands: Set<String>, canDrive: Bool) -> Bool {
        guard canDrive, commands.contains("permissions"), commands.contains("permission"),
              changing == nil, choice.service.options.contains(choice.value),
              let permissions, let current = permissions.states[choice.service] else { return false }
        // Keeping the existing access level is a valid answer to an upgrade
        // request. Resetting a decision never dismisses a pending prompt.
        if permissions.waiting.contains(choice.service) { return choice.value != .undetermined }
        return choice.value != current
    }

    func available(_ change: SimulationChange, commands: Set<String>, canDrive: Bool,
                   support: LocationFlag) -> Bool {
        if case .permission(let choice) = change {
            return available(choice, commands: commands, canDrive: canDrive)
        }
        return canDrive && changing == nil && commands.contains("location")
            && (support != .on || commands.contains("permissions"))
            && change.permitsLocation(permissions, support: support)
    }

    mutating func begin(_ change: SimulationChange, commands: Set<String>, canDrive: Bool,
                        support: LocationFlag = .missing) -> UUID? {
        guard available(change, commands: commands, canDrive: canDrive, support: support) else { return nil }
        let id = UUID()
        changing = change
        permissionWrite = id
        if change != .coordinates { permissionsQueued = true }
        return id
    }

    mutating func finishChange(id: UUID, reread: Bool = false) {
        guard permissionWrite == id else { return }
        permissionWrite = nil
        if changing == .coordinates && !reread { changing = nil } else { permissionsQueued = true }
    }

    mutating func refreshPermissions(commands: Set<String>) {
        if commands.contains("permissions") && active?.readsPermissions != true { permissionsQueued = true }
    }

    func updating(_ preference: DevicePreference) -> Bool { preferenceWrites[preference] != nil }

    func available(_ choice: PreferenceChoice, commands: Set<String>, canDrive: Bool) -> Bool {
        guard canDrive, choice.preference.group.available(in: commands),
              !updating(choice.preference), let current = preferences[choice.preference] else { return false }
        return current.value != choice.value
    }

    mutating func begin(_ choice: PreferenceChoice, commands: Set<String>, canDrive: Bool) -> UUID? {
        guard available(choice, commands: commands, canDrive: canDrive) else { return nil }
        let id = UUID()
        preferenceWrites[choice.preference] = id
        preferences[choice.preference] = nil
        queued.insert(.look)
        return id
    }

    mutating func finishPreference(_ preference: DevicePreference, id: UUID) {
        guard preferenceWrites[preference] == id else { return }
        preferenceWrites[preference] = nil
        queued.insert(.look)
    }

    func available(_ setting: DeviceSetting, commands: Set<String>, canDrive: Bool) -> Bool {
        canDrive && commands.contains(setting.rawValue) && commands.contains(setting.reading.rawValue)
            && pending[setting] == nil
    }

    mutating func begin(_ setting: DeviceSetting) -> UUID? {
        guard pending[setting] == nil else { return nil }
        let id = UUID()
        pending[setting] = id
        observed[setting] = nil
        queued.insert(setting.reading)
        return id
    }

    mutating func finish(_ setting: DeviceSetting, id: UUID) {
        guard pending[setting] == id else { return }
        pending[setting] = nil
        queued.insert(setting.reading)
    }

    mutating func refresh(commands: Set<String>) {
        refreshPermissions(commands: commands)
        for reading in DeviceReading.allCases where commands.contains(reading.rawValue) {
            if active?.readings.contains(reading) != true { queued.insert(reading) }
        }
    }

    mutating func next() -> Batch? {
        guard active == nil else { return nil }
        var ready = queued.subtracting(pending.keys.map(\.reading))
        if !preferenceWrites.isEmpty { ready.remove(.look) }
        let readPermissions = permissionsQueued && permissionWrite == nil
        guard !ready.isEmpty || readPermissions else { return nil }
        let batch = Batch(readings: ready, readsPermissions: readPermissions)
        if readPermissions { permissionsQueued = false }
        queued.subtract(ready)
        active = batch
        return batch
    }

    mutating func accept(_ values: [DeviceSetting: String], for batch: Batch, permissions report: PermissionReport? = nil,
                         preferences: [DevicePreference: PreferenceStatus] = [:]) {
        guard active?.id == batch.id else { return }
        active = nil
        if batch.readsPermissions && !permissionsQueued && permissionWrite == nil {
            permissions = report
            changing = nil
        }
        // An intervening mutation supersedes all fields from its probe.
        let current = batch.readings.subtracting(queued)
        if current.contains(.look) { self.preferences = preferences }
        for setting in DeviceSetting.allCases where current.contains(setting.reading) {
            observed[setting] = values[setting]
        }
    }
}
