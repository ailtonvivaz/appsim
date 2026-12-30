import AppKit
import Darwin

private enum Failure: String, Error {
    case bootstrap, rules, parsing, refresh, menu, stream, observation, access, action, shutdown
}

@MainActor
private final class ReadOnlyTarget: NSObject {
    @objc func choose(_ sender: NSMenuItem) {
        preconditionFailure("Rendering a menu must not invoke its actions.")
    }
}

private func locationChecks(_ raw: JSON, surface: Geometry) throws {
    guard let fix = SimulatedCoordinates(" −10,25 ", "+20.5"), fix.latitude == -10.25, fix.longitude == 20.5,
          SimulatedCoordinates("-90", "180") != nil, SimulatedCoordinates("90", "-180") != nil,
          SimulatedCoordinates("90,01", "0") == nil, SimulatedCoordinates("0", "-180.1") == nil,
          fix.action(on: surface).name == "location",
          fix.action(on: surface).args as? [String: Double] == ["lat": -10.25, "lon": 20.5],
          LocationFlag(true) == .on, LocationFlag(false) == .off, LocationFlag(nil) == .missing,
          LocationFlag(1) == .invalid, LocationFlag("true") == .invalid else { throw Failure.parsing }
    for bad in ["", "-", "1.", "1,2.3", "1,000,000", "1 0", "NaN", "inf", "1e1", "2\n", "0x0"] {
        guard SimulatedCoordinates(bad, "0") == nil, SimulatedCoordinates("0", bad) == nil
        else { throw Failure.parsing }
    }

    var state = DeviceState()
    let commands: Set<String> = ["location", "permissions", "permission"]
    func apply(_ flag: Any?, waiting: Bool = false) throws {
        var reply = raw
        reply["locationServicesEnabled"] = flag
        reply["states"] = ["location": "denied"]
        reply["waiting"] = waiting ? ["location"] : []
        state.refresh(commands: commands)
        guard let batch = state.next(), let report = PermissionReport(reply, on: surface)
        else { throw Failure.refresh }
        state.accept([:], for: batch, permissions: report)
    }
    func allowed(_ change: SimulationChange, _ support: LocationFlag = .on) -> Bool {
        state.available(change, commands: commands, canDrive: true, support: support)
    }
    try apply(nil)
    guard allowed(.coordinates, .missing), allowed(.coordinates, .off), !allowed(.coordinates),
          !allowed(.coordinates, .invalid), !allowed(.services(false), .missing) else { throw Failure.access }
    try apply(1)
    guard !allowed(.coordinates), !allowed(.services(false)) else { throw Failure.access }
    try apply(true, waiting: true)
    guard !allowed(.services(false)) else { throw Failure.access }
    try apply(true)
    guard allowed(.coordinates), !allowed(.services(true)), !allowed(.services(false), .off),
          let id = state.begin(.services(false), commands: commands, canDrive: true, support: .on),
          !allowed(.coordinates), !allowed(.services(false)) else { throw Failure.access }
    state.finishChange(id: id)
    guard !allowed(.coordinates) else { throw Failure.refresh }
    try apply(false)
    let permission = PermissionChoice(service: .location, value: .granted)
    guard !allowed(.coordinates), allowed(.services(true)), allowed(.permission(permission)),
          !state.available(.services(true), commands: commands, canDrive: false, support: .on)
    else { throw Failure.access }
}

@MainActor
private func localChecks() throws {
    let fields = ["width": 402, "height": 874, "revision": 7]
    let surface = try Geometry(["geometry": fields])
    let names = Set(["camera", "microphone", "location", "photos", "photos-add", "calendar", "contacts",
                     "notifications", "tracking", "motion", "speech", "reminders"])
    guard Set(SimulatedPermission.allCases.map(\.rawValue)) == names else { throw Failure.rules }
    let states = Dictionary(uniqueKeysWithValues: names.map { ($0, "undetermined") })
    let raw: JSON = ["geometry": fields, "states": states, "next": "undetermined", "waiting": ["location"]]
    try locationChecks(raw, surface: surface)
    guard let pending = PermissionReport(raw, on: surface), pending.waiting == [.location] else {
        throw Failure.parsing
    }
    for service in SimulatedPermission.allCases {
        var expected: Set<String> = ["granted", "denied", "undetermined"]
        switch service {
        case .contacts, .calendar, .photos: expected.insert("limited")
        case .location: expected.formUnion(["once", "always", "granted_approximate"])
        case .notifications: expected.insert("provisional")
        default: break
        }
        guard Set(service.options.map(\.rawValue)) == expected, service.options.count == expected.count
        else { throw Failure.rules }
        for value in service.options {
            let choice = PermissionChoice(service: service, value: value)
            let action = choice.action(on: surface)
            guard !choice.title.isEmpty, action.name == "permission",
                  action.args as? [String: String] == ["name": service.rawValue, "value": value.rawValue]
            else { throw Failure.rules }
        }
    }
    for bad in [["states": ["camera": "once"]] as JSON, ["states": ["location": "limited"]],
                ["states": ["camera": true]], ["states": ["*": "granted"]], ["next": "always"],
                ["waiting": "camera"], ["waiting": ["location", "location"]], ["waiting": ["missing"]],
                ["geometry": ["width": 402, "height": 874, "revision": 8]]] {
        guard PermissionReport(raw.merging(bad) { _, new in new }, on: surface) == nil
        else { throw Failure.parsing }
    }

    let commands: Set<String> = ["permissions", "permission"]
    let allow = PermissionChoice(service: .location, value: .granted)
    let reset = PermissionChoice(service: .location, value: .undetermined)
    let invalid = PermissionChoice(service: .camera, value: .always)
    var device = DeviceState()
    device.refresh(commands: commands)
    guard let initial = device.next(), initial.readsPermissions, initial.readings.isEmpty else { throw Failure.refresh }
    device.refresh(commands: commands)
    device.accept([:], for: initial, permissions: pending)
    guard device.next() == nil, device.available(allow, commands: commands, canDrive: true),
          !device.available(reset, commands: commands, canDrive: true),
          !device.available(invalid, commands: commands, canDrive: true),
          !device.available(allow, commands: commands, canDrive: false),
          !device.available(allow, commands: ["permissions"], canDrive: true),
          !device.available(allow, commands: ["permission"], canDrive: true) else { throw Failure.access }

    let target = ReadOnlyTarget()
    let controls = PermissionMenu(target: target, action: #selector(ReadOnlyTarget.choose(_:)))
    controls.update(device, commands: commands, connected: true, canDrive: false)
    let leaves = controls.menu.items.flatMap { $0.submenu?.items ?? [] }.filter { !$0.isSeparatorItem }
    guard controls.entry.title.contains("1 Pending"), leaves.count == 43,
          leaves.allSatisfy({ !$0.isEnabled && $0.representedObject is PermissionChoice }),
          leaves.filter({ $0.state == .on }).count == names.count else { throw Failure.menu }

    // Invalidate a probe in progress, change the surface during the write
    // and require a fresh observation before re-enabling actions.
    device.refreshPermissions(commands: commands)
    guard let stale = device.next(), let id = device.begin(.permission(allow), commands: commands, canDrive: true),
          device.begin(.permission(allow), commands: commands, canDrive: true) == nil else { throw Failure.refresh }
    device.changeSurface()
    device.refresh(commands: commands)
    device.finishChange(id: UUID())
    guard device.next() == nil else { throw Failure.refresh }
    device.finishChange(id: id)
    guard let fresh = device.next(), !device.available(allow, commands: commands, canDrive: true)
    else { throw Failure.refresh }
    device.accept([:], for: stale, permissions: pending)
    guard device.permissions == nil, device.changingPermission == allow else { throw Failure.refresh }
    var upgrade = raw
    upgrade["states"] = ["location": "granted"]
    device.accept([:], for: fresh, permissions: PermissionReport(upgrade, on: surface))
    guard device.available(allow, commands: commands, canDrive: true) else { throw Failure.refresh }
    upgrade["waiting"] = [String]()
    device.refresh(commands: commands)
    guard let final = device.next() else { throw Failure.refresh }
    device.accept([:], for: final, permissions: PermissionReport(upgrade, on: surface))
    guard !device.available(allow, commands: commands, canDrive: true),
          device.available(reset, commands: commands, canDrive: true) else { throw Failure.refresh }

    // A combined read started before a change can still provide appearance,
    // but cannot confirm the new permission. Failed reads clear old marks.
    device.refresh(commands: commands.union(["look"]))
    guard let combined = device.next(), combined.readsPermissions, combined.readings == [.look],
          let write = device.begin(.permission(reset), commands: commands, canDrive: true) else { throw Failure.refresh }
    device.finishChange(id: write)
    device.accept([.appearance: "dark"], for: combined, permissions: pending)
    guard device.observed[.appearance] == "dark", device.changingPermission == reset,
          let check = device.next(), check.readsPermissions, check.readings.isEmpty else { throw Failure.refresh }
    device.accept([:], for: check, permissions: nil)
    controls.update(device, commands: commands, connected: true, canDrive: true)
    guard device.permissions == nil, device.changingPermission == nil,
          leaves.allSatisfy({ !$0.isEnabled && $0.state == .off }) else { throw Failure.menu }
    controls.update(device, commands: [], connected: true, canDrive: true)
    guard controls.entry.isHidden, leaves.allSatisfy({ !$0.isEnabled }) else { throw Failure.menu }
}

// Only AppKit menu objects belonging to this process are used. No application
// or window is created. The Python owner checks the independent app's labels.
@MainActor
private final class OffscreenEditor: CoordinateEditing {
    var reply: ((SimulatedCoordinates?) -> Void)?

    func present(for window: NSWindow?, completion: @escaping (SimulatedCoordinates?) -> Void) {
        precondition(window == nil && reply == nil)
        reply = completion
    }

    func cancel() { reply = nil }
}

@MainActor
private final class PermissionCheck {
    private let endpoint: Endpoint
    private let session: Session
    private let phone: PhoneView
    private let root: NSMenu
    private let entry: NSMenuItem
    private let menu: NSMenu
    private let location: NSMenuItem
    private let editor = OffscreenEditor()
    private let locationMenu: NSMenu
    private let services: NSMenuItem
    private let send: NSMenuItem
    private var options: [PermissionValue: NSMenuItem] = [:]
    private var display: DisplayedScreen?
    private var failed = false

    init(_ endpoint: Endpoint) throws {
        self.endpoint = endpoint
        session = Session(endpoint)
        phone = PhoneView(session: session, coordinateEditor: editor)
        phone.frame = NSRect(x: 0, y: 0, width: 446, height: 948)
        root = phone.makeDeviceMenu()
        guard let entry = root.item(withTitle: "Simulated Permissions"), let menu = entry.submenu,
              let location = menu.items.first(where: { $0.title.hasPrefix("Location ·") }),
              let choices = location.submenu else { throw Failure.menu }
        self.entry = entry
        self.menu = menu
        self.location = location
        guard let submenu = root.item(withTitle: "Simulated Location")?.submenu,
              let services = submenu.items.first(where: { $0.title.hasPrefix("Location Services") }),
              let send = submenu.item(withTitle: "Send Coordinates…"),
              services.target === phone, send.target === phone else { throw Failure.menu }
        self.locationMenu = submenu
        self.services = services
        self.send = send
        for item in choices.items where !item.isSeparatorItem {
            guard let choice = item.representedObject as? PermissionChoice, choice.service == .location,
                  item.target === phone, let action = item.action, phone.responds(to: action),
                  item.title == choice.title, options[choice.value] == nil else { throw Failure.menu }
            options[choice.value] = item
        }
        guard options.count == SimulatedPermission.location.options.count, phone.window == nil
        else { throw Failure.menu }
    }

    private func wait(_ reason: Failure, seconds: Double = 5, until ready: () -> Bool) throws {
        let deadline = now() + seconds
        while !ready() {
            if failed && reason != .shutdown { throw Failure.stream }
            guard now() < deadline else { throw reason }
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
    }

    private func matches(_ value: PermissionValue, waiting: Bool = false) -> Bool {
        !entry.isHidden && entry.title.contains("1 Pending") == waiting &&
            location.title.contains("Pending") == waiting && options[value]?.state == .on &&
            options.values.filter { $0.state == .on }.count == 1
    }

    private func choose(_ value: PermissionValue, allowed: Bool = true) throws {
        guard let item = options[value], let action = item.action,
              item.isEnabled == allowed, phone.validateMenuItem(item) == allowed else { throw Failure.access }
        _ = phone.perform(action, with: item)
        // Repeated direct delivery must not issue another mutation.
        _ = phone.perform(action, with: item)
        guard options.values.allSatisfy({ !$0.isEnabled && !phone.validateMenuItem($0) }) else { throw Failure.action }
        if allowed {
            guard options.values.allSatisfy({ $0.state == .off }), location.title.contains("Updating")
            else { throw Failure.action }
            try wait(.action) { matches(value) }
        }
    }

    private func changeAppState(_ value: String) throws {
        guard let group = root.item(withTitle: DeviceSetting.appState.title)?.submenu,
              let item = group.items.first(where: { ($0.representedObject as? DeviceChoice)?.value == value }),
              let action = item.action, phone.validateMenuItem(item) else { throw Failure.menu }
        _ = phone.perform(action, with: item)
        try wait(.action) { item.state == .on && item.isEnabled }
    }

    private func invoke(_ item: NSMenuItem, allowed: Bool) throws {
        guard let action = item.action, phone.responds(to: action), item.isEnabled == allowed,
              phone.validateMenuItem(item) == allowed else { throw Failure.access }
        _ = phone.perform(action, with: item)
        _ = phone.perform(action, with: item)
    }

    private func checkLocation(_ mode: String) throws {
        try wait(.observation) { matches(.granted) && !services.isHidden }
        if mode == "location-observe" {
            try invoke(services, allowed: false)
            try invoke(send, allowed: false)
            guard services.state == .on, editor.reply == nil else { throw Failure.access }
        } else if mode == "location-off" || mode == "location-on" {
            let enabled = mode == "location-on"
            guard (services.state == .on) != enabled else { throw Failure.observation }
            try invoke(services, allowed: true)
            guard !services.isEnabled, !send.isEnabled, services.title.contains("Updating")
            else { throw Failure.action }
            try wait(.action) { services.isEnabled && (services.state == .on) == enabled }
            guard send.isEnabled == enabled, matches(.granted) else { throw Failure.access }
            if !enabled { try invoke(send, allowed: false) }
        } else if mode == "location-stale" {
            // Another client switches services off while the form is open.
            // This peer must be the only writer counted by the Python owner.
            phone.menuDidClose(locationMenu)
            try invoke(send, allowed: true)
            guard let submit = editor.reply, let point = SimulatedCoordinates("1", "2"),
                  let display else { throw Failure.action }
            let peer = try Connection(endpoint, expected: display.build)
            _ = try peer.send("location", args: ["enabled": false], before: now() + 4, current: { true })
            editor.cancel()
            submit(point)
            try wait(.observation) { services.isEnabled && services.state == .off && !send.isEnabled }
        } else if mode == "location-fix" {
            guard let point = SimulatedCoordinates("−10,25", "20.5") else { throw Failure.parsing }
            try invoke(send, allowed: true)
            guard let cancel = editor.reply, !services.isEnabled else { throw Failure.action }
            editor.cancel()
            cancel(nil)
            try invoke(send, allowed: true)
            guard let submit = editor.reply else { throw Failure.action }
            editor.cancel()
            cancel(point) // A late callback from the first sheet must not close the new one.
            submit(point)
            submit(point)
            guard !send.isEnabled else { throw Failure.action }
            try wait(.action) { send.isEnabled }
            try invoke(send, allowed: true)
            guard let stale = editor.reply else { throw Failure.action }
            phone.reconnecting("Reconnecting…")
            stale(point)
        } else { throw Failure.bootstrap }
        guard editor.reply == nil else { throw Failure.action }
    }

    func run(_ mode: String) throws {
        session.start(present: { [self] frame, screen in
            if display == screen { return .accepted }
            let result = phone.present(frame, screen)
            if result == .accepted { display = screen }
            return result
        }, status: phone.reconnecting, failed: { [self] in failed = true })
        try wait(.stream, seconds: 10) { display != nil }
        let selected = mode.hasPrefix("location-") ? locationMenu : menu
        phone.menuWillOpen(selected)
        defer { phone.menuDidClose(selected) }
        switch mode {
        case "observe", "deny":
            try wait(.observation) { matches(.undetermined, waiting: true) }
            try invoke(services, allowed: false)
            try choose(.denied, allowed: mode == "deny")
            if mode == "observe", !matches(.undetermined, waiting: true) { throw Failure.access }
        case "recover":
            try wait(.observation) { matches(.denied) }
            try changeAppState("background")
            try choose(.once)
            try changeAppState("foreground")
        case "reset":
            try wait(.observation) { matches(.once) }
            try choose(.undetermined)
        default: try checkLocation(mode)
        }
        phone.reconnecting("Reconnecting…")
        guard options.values.allSatisfy({ !$0.isEnabled && $0.state == .off }), phone.window == nil,
              !services.isEnabled, services.state == .off, !send.isEnabled
        else { throw Failure.menu }
    }

    func close() throws {
        var done = false
        session.close { done = true }
        try wait(.shutdown, seconds: 4) { done }
    }
}

@main
private enum ViewerPermissions {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            let args = CommandLine.arguments
            if args.count == 2, args[1] == "--local" {
                try localChecks()
            } else {
                guard args.count == 3, args[1].hasPrefix("/") else { throw Failure.bootstrap }
                let life = Lifetime()
                let line = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
                let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]),
                                        grant: try Grant.parse(line), life: life)
                let check = try PermissionCheck(endpoint)
                do { try check.run(args[2]) }
                catch { try? check.close(); throw error }
                try check.close()
            }
            print("Simulated permission menu checks passed")
        } catch {
            let reason = (error as? Failure)?.rawValue ?? "bridge"
            fputs("Simulated permission menu check failed during \(reason).\n", stderr)
            exit(3)
        }
    }
}
