import AppKit
import Darwin

// Drive only this process's offscreen menu. A Python client with a separate
// credential verifies the resulting traits and simulated lifecycle.
private enum Failure: String, Error {
    case bootstrap, menu, stream, observation, access, action, pending, disconnected, shutdown
}

@MainActor
private final class DeviceCheck {
    private let session: Session
    private let phone: PhoneView
    private let menu: NSMenu
    private var controls: [DeviceSetting: [String: NSMenuItem]] = [:]
    private var rendered: DisplayedScreen?
    private var failed = false

    init(_ endpoint: Endpoint) throws {
        session = Session(endpoint)
        phone = PhoneView(session: session)
        phone.frame = NSRect(x: 0, y: 0, width: 446, height: 948)
        menu = phone.makeDeviceMenu()
        guard phone.window == nil, menu.title == "Device", menu.delegate === phone else { throw Failure.menu }
        for kind in DeviceSetting.allCases {
            guard let group = menu.item(withTitle: kind.title)?.submenu else { throw Failure.menu }
            for item in group.items where !item.isSeparatorItem {
                guard let choice = item.representedObject as? DeviceChoice, choice.setting == kind,
                      item.title == choice.title, item.target === phone, let action = item.action,
                      phone.responds(to: action), controls[kind]?[choice.value] == nil else { throw Failure.menu }
                controls[kind, default: [:]][choice.value] = item
            }
            guard controls[kind]?.count == kind.choices.count else { throw Failure.menu }
        }
    }

    private func selected(_ kind: DeviceSetting) -> String? {
        guard let checked = controls[kind]?.filter({ $0.value.state == .on }), checked.count == 1 else { return nil }
        return checked.first?.key
    }

    private func enabled(_ expected: Bool) -> Bool {
        controls.values.allSatisfy { group in
            group.values.allSatisfy { $0.isEnabled == expected && phone.validateMenuItem($0) == expected }
        }
    }

    private func wait(_ reason: Failure, seconds: Double = 5, until ready: () -> Bool) throws {
        let deadline = now() + seconds
        while !ready() {
            if failed && reason != .shutdown { throw Failure.stream }
            guard now() < deadline else { throw reason }
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
        }
    }

    private func choose(_ kind: DeviceSetting, _ value: String, allowed: Bool = true) throws {
        guard let item = controls[kind]?[value], let selector = item.action,
              item.isEnabled == allowed, phone.validateMenuItem(item) == allowed else { throw Failure.access }
        let before = selected(kind)
        // Deliberately invoke even a disabled selector to check the action's
        // own permission guard. Never post an event or open a menu onscreen.
        _ = phone.perform(selector, with: item)
        guard !phone.validateMenuItem(item), !item.isEnabled,
              selected(kind) == (allowed ? nil : before) else { throw Failure.pending }
    }

    private func matches(_ style: String, _ size: String, _ phase: String) -> Bool {
        selected(.appearance) == style && selected(.textSize) == size && selected(.appState) == phase
    }

    func run(_ mode: String) throws {
        let driver = mode != "observe"
        guard enabled(false) else { throw Failure.access }
        session.start(present: { [self] picture, display in
            // An offscreen layer has no window compositor to consume further
            // frames. Keep draining the real stream after its first image.
            if rendered == display { return .accepted }
            let result = phone.present(picture, display)
            if result == .accepted { rendered = display }
            return result
        }, status: phone.reconnecting, failed: { [self] in failed = true })
        try wait(.stream, seconds: 10) { rendered != nil }
        try wait(.observation) { DeviceSetting.allCases.allSatisfy { selected($0) != nil } }
        guard session.canDrive == driver, enabled(driver) else { throw Failure.access }
        let rotate = phone.rotationItem
        let rotatable = driver && mode != "fixed"
        guard phone.validateMenuItem(rotate) == rotatable, rotate.isEnabled == rotatable,
              rotate.keyEquivalent == "r" else { throw Failure.access }
        if mode == "fixed" {
            guard let action = rotate.action, rotate.title.contains("Portrait Only"),
                  let display = rendered, display.rotation == .fixed(.portrait) else { throw Failure.menu }
            // Deliberately invoke the disabled selector and confirm that
            // subsequent input still uses the original surface.
            _ = phone.perform(action, with: rotate)
            try choose(.appearance, "dark")
            try wait(.action) { selected(.appearance) == "dark" && enabled(true) }
            guard display == rendered, !rotate.isEnabled, !phone.validateMenuItem(rotate)
            else { throw Failure.access }
            return
        }
        if mode != "apply", !matches("dark", "XL", "background") { throw Failure.observation }
        switch mode {
        case "apply":
            try choose(.appearance, "system")
            try wait(.action) { ["light", "dark"].contains(selected(.appearance) ?? "") && enabled(true) }
            // Both mutations share one look observation. Neither may restore
            // an older checkmark while the other change is pending.
            try choose(.appearance, "dark")
            try choose(.textSize, "XL")
            try wait(.action) { matches("dark", "XL", "foreground") && enabled(true) }
            try choose(.appState, "background")
            try wait(.action) { matches("dark", "XL", "background") && enabled(true) }
        case "observe":
            try choose(.appearance, "light", allowed: false)
            try choose(.textSize, "L", allowed: false)
            try choose(.appState, "foreground", allowed: false)
            guard enabled(false), matches("dark", "XL", "background") else { throw Failure.access }
        case "restore":
            try choose(.appState, "foreground")
            try wait(.action) { matches("dark", "XL", "foreground") && enabled(true) }
            try choose(.appearance, "light")
            try choose(.textSize, "L")
            try wait(.action) { matches("light", "L", "foreground") && enabled(true) }
        default: throw Failure.bootstrap
        }
        phone.reconnecting("Reconnecting…")
        guard enabled(false), DeviceSetting.allCases.allSatisfy({ selected($0) == nil }),
              phone.window == nil else { throw Failure.disconnected }
    }

    func close() throws {
        var done = false
        session.close { done = true }
        try wait(.shutdown, seconds: 3) { done }
    }
}

@main
private enum LiveDevice {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            let args = CommandLine.arguments
            guard args.count == 3, args[1].hasPrefix("/"), ["apply", "observe", "restore", "fixed"].contains(args[2])
            else { throw Failure.bootstrap }
            let life = Lifetime()
            let line = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
            let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]), grant: try Grant.parse(line), life: life)
            let check = try DeviceCheck(endpoint)
            do { try check.run(args[2]) }
            catch { try? check.close(); throw error }
            try check.close()
            print("Device menu checks passed")
        } catch let failure as Failure {
            fputs("Device menu check failed during \(failure.rawValue).\n", stderr)
            exit(3)
        } catch {
            exit(2)
        }
    }
}
