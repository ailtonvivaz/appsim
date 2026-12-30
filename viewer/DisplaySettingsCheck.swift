import Foundation

func checkDisplaySettings() throws {
    let displayOnly: Set<String> = ["look", "display_setting"]
    let signalsOnly: Set<String> = ["look", "accessibility_setting"]
    let commands = displayOnly.union(signalsOnly)
    for group in PreferenceGroup.allCases {
        let other: PreferenceGroup = group == .display ? .signals : .display
        let hello: JSON = ["commands": ["look", group.rawValue], "can_drive": true,
                           "fidelity": [group.rawValue: "simulated"]]
        guard group.supported(by: hello), !other.supported(by: hello),
              !group.supported(by: hello.filter { $0.key != "can_drive" }),
              group.supported(by: hello.merging(["can_drive": false]) { _, next in next })
        else { throw ViewerError.check("preference negotiation") }
        for change: JSON in [
            ["commands": ["look"]], ["commands": [group.rawValue]], ["can_drive": NSNull()],
            ["can_drive": 1], ["fidelity": [:]], ["fidelity": [group.rawValue: "other"]]
        ] {
            guard !group.supported(by: hello.merging(change) { _, next in next })
            else { throw ViewerError.check("invalid preference capability") }
        }
        var mixed = hello
        mixed["commands"] = Array(commands)
        mixed["fidelity"] = [group.rawValue: "simulated", other.rawValue: "other"]
        guard group.supported(by: mixed), !other.supported(by: mixed)
        else { throw ViewerError.check("independent preference capabilities") }
    }

    let surface = ["width": 402, "height": 874, "revision": 1]
    let geometry = try Geometry(["geometry": surface])
    let fields: JSON = [
        "reduce_motion": ["value": "system", "enabled": true] as JSON,
        "reduce_transparency": ["value": "on", "enabled": true] as JSON,
        "bold_text": ["value": "off", "enabled": false] as JSON,
        "increase_contrast": ["value": "system", "enabled": false] as JSON
    ]
    let flags: JSON = [
        "voice_over": ["value": "system", "enabled": true] as JSON,
        "switch_control": ["value": "system", "enabled": false] as JSON,
        "assistive_touch": ["value": "on", "enabled": true] as JSON,
        "speak_screen": ["value": "off", "enabled": false] as JSON,
        "speak_selection": ["value": "on", "enabled": true] as JSON,
        "guided_access": ["value": "off", "enabled": false] as JSON,
        "invert_colors": ["value": "system", "enabled": false] as JSON,
        "grayscale": ["value": "system", "enabled": true] as JSON
    ]
    let legacy: JSON = ["geometry": surface, "display_settings": fields, "reduceMotion": true]
    let signals: JSON = ["geometry": surface, "accessibility_settings": flags]
    let look = legacy.merging(signals) { _, next in next }
    func read(_ reply: JSON, _ shared: Set<String>) -> [DevicePreference: PreferenceStatus] {
        PreferenceStatus.read(reply, on: geometry, commands: shared)
    }
    let display = read(legacy, displayOnly)
    let status = read(signals, signalsOnly)
    let report = read(look, commands)
    guard display.count == 4, status.count == 8, report.count == 12,
          read(look, displayOnly) == display, read(look, signalsOnly) == status,
          read(legacy, commands) == display, read(signals, commands) == status,
          read(look, ["look"]).isEmpty, read(signals, displayOnly).isEmpty, read(legacy, signalsOnly).isEmpty,
          report[.voiceOver]?.title == "System (On)", report[.switchControl]?.title == "System (Off)",
          report[.assistiveTouch]?.title == "On", report[.speakScreen]?.title == "Off",
          report[.reduceMotion]?.title == "System (On)",
          report[.reduceTransparency]?.title == "On", report[.boldText]?.title == "Off",
          report[.increaseContrast]?.title == "System (Off)" else { throw ViewerError.check("preference maps") }
    let stale: JSON = ["geometry": ["width": 402, "height": 874, "revision": 2]]
    guard read(look.merging(stale) { _, next in next }, commands).isEmpty
    else { throw ViewerError.check("stale preference geometry") }
    for change: JSON in [
        ["reduceMotion": false], ["reduceMotion": 1], ["display_settings": NSNull()],
        ["display_settings": fields.filter { $0.key != "bold_text" }],
        ["display_settings": fields.merging(["extra": false]) { _, next in next }],
        ["display_settings": flags]
    ] {
        guard read(look.merging(change) { _, next in next }, commands) == status
        else { throw ViewerError.check("isolated display map") }
    }
    for change: JSON in [
        ["accessibility_settings": NSNull()], ["accessibility_settings": fields],
        ["accessibility_settings": flags.filter { $0.key != "speak_selection" }],
        ["accessibility_settings": flags.merging(["bold_text": false]) { _, next in next }]
    ] {
        guard read(look.merging(change) { _, next in next }, commands) == display
        else { throw ViewerError.check("isolated accessibility map") }
    }
    for invalid: JSON in [
        ["value": "on", "enabled": false], ["value": "off", "enabled": true],
        ["value": "system", "enabled": 0], ["value": "system"], ["value": "unknown", "enabled": true],
        ["value": "off", "enabled": false, "extra": true]
    ] {
        var broken = fields
        broken["bold_text"] = invalid
        var badFlags = flags
        badFlags["voice_over"] = invalid
        guard read(look.merging(["display_settings": broken]) { _, next in next }, commands) == status,
              read(look.merging(["accessibility_settings": badFlags]) { _, next in next }, commands) == display
        else { throw ViewerError.check("invalid preference value") }
    }

    var state = DeviceState()
    state.refresh(commands: commands)
    guard let first = state.next(), first.readings == [.look] else { throw ViewerError.invalid }
    state.accept([:], for: first, preferences: report)
    for preference in DevicePreference.allCases {
        let isSignal = flags[preference.rawValue] != nil
        let command = isSignal ? "accessibility_setting" : "display_setting"
        let other = isSignal ? "display_setting" : "accessibility_setting"
        for value in PreferenceValue.allCases {
            let choice = PreferenceChoice(preference, value)
            let action = choice.action(on: geometry)
            guard action.name == command, action.geometry == geometry, action.args.count == 2,
                  action.args["name"] as? String == preference.rawValue, action.args["value"] as? String == value.rawValue,
                  PreferenceChoice(action: action) == choice,
                  PreferenceChoice(action: Action(other, action.args, geometry)) == nil,
                  state.available(choice, commands: commands, canDrive: true) == (report[preference]?.value != value),
                  !state.available(choice, commands: commands, canDrive: false),
                  !state.available(choice, commands: ["look", other], canDrive: true),
                  !state.available(choice, commands: [command], canDrive: true)
            else { throw ViewerError.invalid }
        }
    }

    for invalid: JSON in [
        ["name": "voice_over", "value": true], ["name": "voice_over", "value": "unknown"],
        ["name": "voice_over", "value": "on", "revision": 1], ["name": "unknown", "value": "system"]
    ] {
        guard PreferenceChoice(action: Action("accessibility_setting", invalid, geometry)) == nil
        else { throw ViewerError.check("invalid signal action") }
    }

    // Explicit On differs from System even when both currently resolve to
    // true. A stale observation cannot restore the old checkmark.
    let motion = PreferenceChoice(.reduceMotion, .on)
    let voice = PreferenceChoice(.voiceOver, .on)
    state.refresh(commands: commands)
    guard let delayed = state.next(),
          state.begin(motion, commands: commands, canDrive: false) == nil,
          let token = state.begin(motion, commands: commands, canDrive: true),
          state.begin(motion, commands: commands, canDrive: true) == nil,
          state.begin(voice, commands: commands, canDrive: false) == nil,
          let other = state.begin(voice, commands: commands, canDrive: true),
          state.begin(voice, commands: commands, canDrive: true) == nil,
          let theme = state.begin(.appearance) else { throw ViewerError.invalid }
    state.accept([.appearance: "light"], for: delayed, preferences: report)
    state.finish(.appearance, id: theme)
    guard state.preferences[.reduceMotion] == nil, state.preferences[.voiceOver] == nil,
          state.observed.isEmpty, state.next() == nil
    else { throw ViewerError.invalid }
    state.changeSurface()
    state.refresh(commands: commands)
    state.finishPreference(.reduceMotion, id: UUID())
    guard state.updating(.reduceMotion), state.next() == nil else { throw ViewerError.invalid }
    state.finishPreference(.reduceMotion, id: token)
    state.finishPreference(.voiceOver, id: token)
    guard state.updating(.voiceOver), state.next() == nil else { throw ViewerError.invalid }
    state.finishPreference(.voiceOver, id: other)
    guard let fresh = state.next(), fresh.readings == [.look],
          !state.available(motion, commands: commands, canDrive: true) else { throw ViewerError.invalid }
    // A receipt alone never establishes that the preference changed.
    state.accept([.appearance: "dark"], for: fresh, preferences: report)
    guard state.preferences[.reduceMotion]?.value == .system, state.preferences[.voiceOver]?.value == .system,
          state.observed[.appearance] == "dark",
          state.next() == nil else { throw ViewerError.invalid }
    state = DeviceState()
    state.accept([:], for: fresh, preferences: report)
    guard state.preferences.isEmpty else { throw ViewerError.invalid }
}
