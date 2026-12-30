import AppKit

@MainActor
final class LocationMenu {
    let menu = NSMenu(title: "Simulated Location")
    let entry = NSMenuItem(title: "Simulated Location", action: nil, keyEquivalent: "")
    private let access = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let services: NSMenuItem
    private let send: NSMenuItem

    init(target: AnyObject, toggle: Selector, edit: Selector) {
        services = NSMenuItem(title: "Location Services", action: toggle, keyEquivalent: "")
        send = NSMenuItem(title: "Send Coordinates…", action: edit, keyEquivalent: "")
        entry.submenu = menu
        services.target = target
        send.target = target
        services.toolTip = "Turning off clears the simulated location without changing the app’s permission."
        send.toolTip = "Send a fictional location to this instance. The app needs permission to read it."
        services.setAccessibilityHelp(services.toolTip)
        send.setAccessibilityHelp(send.toolTip)
        menu.addItem(access)
        menu.addItem(.separator())
        menu.addItem(services)
        menu.addItem(send)
    }

    func update(_ device: DeviceState, support: LocationFlag, commands: Set<String>,
                connected: Bool, canDrive: Bool) {
        entry.isHidden = connected && !commands.contains("location")
        let report = connected ? device.permissions : nil
        let state = report?.locationServices ?? .missing
        if device.changingPermission?.service == .location {
            access.title = "App Access · Updating…"
        } else if report?.waiting.contains(.location) == true {
            access.title = "Pending · Answer in Simulated Permissions"
        } else if let saved = report?.states[.location] {
            access.title = "Saved Access · " + PermissionChoice(service: .location, value: saved).status
        } else {
            access.title = "App Access Unavailable"
        }
        services.isHidden = support == .missing || support == .off
        services.state = state == .on && support == .on ? .on : .off
        if case .services = device.changing {
            services.title = "Location Services · Updating…"
        } else if support != .on || (state != .on && state != .off) {
            services.title = device.readingPermissions ? "Checking Location Services…" : "Location Services Unavailable"
        } else {
            services.title = "Location Services"
        }
        send.title = device.changing == .coordinates ? "Sending Coordinates…" : "Send Coordinates…"
        access.setAccessibilityLabel(access.title)
        services.setAccessibilityLabel(services.title)
        send.setAccessibilityLabel(send.title)
        services.isEnabled = device.available(.services(state != .on), commands: commands,
                                              canDrive: canDrive && connected, support: support)
        send.isEnabled = device.available(.coordinates, commands: commands,
                                          canDrive: canDrive && connected, support: support)
    }
}

@MainActor
protocol CoordinateEditing: AnyObject {
    func present(for window: NSWindow?, completion: @escaping (SimulatedCoordinates?) -> Void)
    func cancel()
}

@MainActor
final class CoordinateSheet: NSObject, CoordinateEditing, NSTextFieldDelegate {
    private var alert: NSAlert?
    private let latitude = NSTextField(string: "")
    private let longitude = NSTextField(string: "")
    private let issue = NSTextField(labelWithString: "")

    func present(for window: NSWindow?, completion: @escaping (SimulatedCoordinates?) -> Void) {
        guard let window, alert == nil else { completion(nil); return }
        let panel = NSAlert()
        alert = panel
        panel.messageText = "Send Simulated Coordinates"
        panel.informativeText = "Enter a fictional location. Use a decimal point or comma without grouping digits."
        let send = panel.addButton(withTitle: "Send")
        send.isEnabled = false
        send.keyEquivalent = "\r"
        panel.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 304, height: 132))
        for (field, label, y) in [(latitude, "Latitude (−90 to 90)", CGFloat(86)),
                                  (longitude, "Longitude (−180 to 180)", CGFloat(30))] {
            let title = NSTextField(labelWithString: label)
            title.frame = NSRect(x: 0, y: y + 25, width: 304, height: 20)
            field.frame = NSRect(x: 0, y: y, width: 304, height: 23)
            field.setAccessibilityLabel(label)
            field.isAutomaticTextCompletionEnabled = false
            field.delegate = self
            form.addSubview(title)
            form.addSubview(field)
        }
        issue.frame = NSRect(x: 0, y: 0, width: 304, height: 20)
        issue.textColor = .systemRed
        form.addSubview(issue)
        panel.accessoryView = form
        panel.window.initialFirstResponder = latitude
        latitude.nextKeyView = longitude
        longitude.nextKeyView = send
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel, self.alert === panel else { return }
            let fix = response == .alertFirstButtonReturn
                ? SimulatedCoordinates(self.latitude.stringValue, self.longitude.stringValue) : nil
            self.clear()
            completion(fix)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        let lat = SimulatedCoordinates.component(latitude.stringValue, limit: 90)
        let lon = SimulatedCoordinates.component(longitude.stringValue, limit: 180)
        alert?.buttons.first?.isEnabled = lat != nil && lon != nil
        if lat == nil && !latitude.stringValue.isEmpty { issue.stringValue = "Enter a latitude from −90 to 90." }
        else if lon == nil && !longitude.stringValue.isEmpty { issue.stringValue = "Enter a longitude from −180 to 180." }
        else { issue.stringValue = "" }
    }

    private func clear() {
        _ = alert?.window.makeFirstResponder(nil)
        latitude.stringValue = ""
        longitude.stringValue = ""
        issue.stringValue = ""
        alert = nil
    }

    func cancel() {
        guard let panel = alert else { return }
        clear()
        panel.window.sheetParent?.endSheet(panel.window, returnCode: .cancel)
    }
}
