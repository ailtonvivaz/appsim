import AppKit

// Commands and look maps are independent. Older engines can offer only
// display settings, or just the legacy reduceMotion boolean.
enum PreferenceGroup: String, CaseIterable {
    case display = "display_setting"
    case signals = "accessibility_setting"

    var title: String { self == .display ? "Display Accessibility" : "Accessibility Signals" }
    var field: String { self == .display ? "display_settings" : "accessibility_settings" }
    var preferences: [DevicePreference] { DevicePreference.allCases.filter { $0.group == self } }

    func available(in commands: Set<String>) -> Bool {
        commands.contains("look") && commands.contains(rawValue)
    }

    func supported(by hello: JSON) -> Bool {
        guard let commands = hello["commands"] as? [String], available(in: Set(commands)),
              let fidelity = hello["fidelity"] as? JSON, fidelity[rawValue] as? String == "simulated",
              boolean(hello["can_drive"]) != nil else { return false }
        return true
    }
}

enum DevicePreference: String, CaseIterable {
    case reduceMotion = "reduce_motion"
    case reduceTransparency = "reduce_transparency"
    case boldText = "bold_text"
    case increaseContrast = "increase_contrast"
    case voiceOver = "voice_over"
    case switchControl = "switch_control"
    case assistiveTouch = "assistive_touch"
    case speakScreen = "speak_screen"
    case speakSelection = "speak_selection"
    case guidedAccess = "guided_access"
    case invertColors = "invert_colors"
    case grayscale

    var group: PreferenceGroup {
        switch self {
        case .reduceMotion, .reduceTransparency, .boldText, .increaseContrast: return .display
        case .voiceOver, .switchControl, .assistiveTouch, .speakScreen, .speakSelection,
             .guidedAccess, .invertColors, .grayscale: return .signals
        }
    }

    var title: String {
        switch self {
        case .reduceMotion: return "Reduce Motion"
        case .reduceTransparency: return "Reduce Transparency"
        case .boldText: return "Bold Text"
        case .increaseContrast: return "Increase Contrast"
        case .voiceOver: return "VoiceOver"
        case .switchControl: return "Switch Control"
        case .assistiveTouch: return "AssistiveTouch"
        case .speakScreen: return "Speak Screen"
        case .speakSelection: return "Speak Selection"
        case .guidedAccess: return "Guided Access"
        case .invertColors: return "Invert Colors"
        case .grayscale: return "Grayscale"
        }
    }
}

enum PreferenceValue: String, CaseIterable {
    case system, on, off

    var title: String {
        switch self {
        case .system: return "System"
        case .on: return "On"
        case .off: return "Off"
        }
    }
}

struct PreferenceChoice: Equatable {
    let preference: DevicePreference
    let value: PreferenceValue

    init(_ preference: DevicePreference, _ value: PreferenceValue) {
        self.preference = preference
        self.value = value
    }

    init?(action: Action) {
        let args = action.args
        guard args.count == 2, let name = args["name"] as? String,
              let preference = DevicePreference(rawValue: name), preference.group.rawValue == action.name,
              let raw = args["value"] as? String, let value = PreferenceValue(rawValue: raw) else { return nil }
        self.init(preference, value)
    }

    func action(on geometry: Geometry) -> Action {
        Action(preference.group.rawValue, ["name": preference.rawValue, "value": value.rawValue], geometry)
    }
}

struct PreferenceStatus: Equatable {
    let value: PreferenceValue
    let enabled: Bool

    var title: String {
        value == .system ? "System (\(enabled ? "On" : "Off"))" : value.title
    }

    // The selected override and effective flag come from one look response.
    // A contradictory or incomplete snapshot cannot establish a checkmark.
    static func read(_ reply: JSON, on geometry: Geometry, commands: Set<String>) -> [DevicePreference: Self] {
        guard (try? Geometry(reply)) == geometry else { return [:] }
        var observed: [DevicePreference: Self] = [:]
        for group in PreferenceGroup.allCases where group.available(in: commands) {
            observed.merge(read(group, in: reply)) { _, new in new }
        }
        return observed
    }

    private static func read(_ group: PreferenceGroup, in reply: JSON) -> [DevicePreference: Self] {
        let names = group.preferences
        guard let settings = reply[group.field] as? JSON, settings.count == names.count else { return [:] }
        var result: [DevicePreference: Self] = [:]
        for preference in names {
            guard let entry = settings[preference.rawValue] as? JSON, entry.count == 2,
                  let raw = entry["value"] as? String, let value = PreferenceValue(rawValue: raw),
                  let enabled = boolean(entry["enabled"]), value == .system || (value == .on) == enabled
            else { return [:] }
            result[preference] = Self(value: value, enabled: enabled)
        }
        if group == .display, result[.reduceMotion]?.enabled != boolean(reply["reduceMotion"]) { return [:] }
        return result
    }
}

@MainActor
final class PreferenceMenu {
    let entry: NSMenuItem
    private let group: PreferenceGroup
    private var rows: [DevicePreference: NSMenuItem] = [:]
    private var choices: [NSMenuItem] = []

    init(_ group: PreferenceGroup, target: AnyObject, action: Selector) {
        self.group = group
        entry = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: entry.title)
        entry.submenu = menu
        if group == .signals {
            entry.toolTip = "Report status to this app without starting services or filtering screenshots and recordings."
            menu.addItem(.sectionHeader(title: "App status only · No services or filters"))
        } else {
            entry.toolTip = "Changes affect only this app instance."
        }
        entry.setAccessibilityHelp(entry.toolTip)
        for preference in group.preferences {
            let row = menu.addItem(withTitle: preference.title, action: nil, keyEquivalent: "")
            rows[preference] = row
            let options = NSMenu(title: preference.title)
            row.submenu = options
            for value in PreferenceValue.allCases {
                let item = options.addItem(withTitle: value.title, action: action, keyEquivalent: "")
                item.target = target
                item.representedObject = PreferenceChoice(preference, value)
                let label = group == .signals ? "Simulated \(preference.title) status" : preference.title
                item.setAccessibilityLabel("\(label), \(value.title)")
                if value == .system {
                    item.toolTip = "Clear this override and follow the system setting."
                    item.setAccessibilityHelp(item.toolTip)
                }
                choices.append(item)
            }
        }
    }

    func update(_ device: DeviceState, commands: Set<String>, connected: Bool, canDrive: Bool) {
        entry.isHidden = !connected || !group.available(in: commands)
        for (preference, row) in rows {
            let status: String
            if device.updating(preference) { status = "Updating…" }
            else if let observed = device.preferences[preference] { status = observed.title }
            else { status = device.readingPreferences ? "Checking…" : "Unavailable" }
            let label = "\(preference.title) · \(status)"
            if row.title != label {
                row.title = label
                row.setAccessibilityLabel(label)
            }
        }
        for item in choices {
            guard let choice = item.representedObject as? PreferenceChoice else { continue }
            let selected = !entry.isHidden && device.preferences[choice.preference]?.value == choice.value
            item.state = selected ? .on : .off
            item.isEnabled = device.available(choice, commands: commands, canDrive: connected && canDrive)
        }
    }
}
