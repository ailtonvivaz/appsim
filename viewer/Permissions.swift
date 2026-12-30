import AppKit

enum SimulatedPermission: String, CaseIterable {
    case location, camera, microphone, photos
    case photosAdd = "photos-add"
    case notifications, contacts, calendar, reminders, motion, speech, tracking

    var title: String {
        switch self {
        case .location: return "Location"
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .photos: return "Photo Library"
        case .photosAdd: return "Add to Photos"
        case .notifications: return "Notifications"
        case .contacts: return "Contacts"
        case .calendar: return "Calendar"
        case .reminders: return "Reminders"
        case .motion: return "Motion & Fitness"
        case .speech: return "Speech Recognition"
        case .tracking: return "Tracking"
        }
    }

    var options: [PermissionValue] {
        switch self {
        case .location: return [.once, .granted, .approximate, .always, .denied, .undetermined]
        case .calendar, .contacts, .photos: return [.granted, .limited, .denied, .undetermined]
        case .notifications: return [.granted, .provisional, .denied, .undetermined]
        default: return [.granted, .denied, .undetermined]
        }
    }
}

enum PermissionValue: String {
    case granted, denied, undetermined, once, always, limited, provisional
    case approximate = "granted_approximate"

    var requestPolicy: String? {
        switch self {
        case .undetermined: return "Ask"
        case .granted: return "Allow Automatically"
        case .denied: return "Deny Automatically"
        default: return nil
        }
    }
}

struct PermissionChoice: Equatable {
    let service: SimulatedPermission
    let value: PermissionValue

    var title: String {
        switch value {
        case .undetermined: return "Reset Decision"
        case .denied: return "Don’t Allow"
        case .granted:
            switch service {
            case .location: return "While Using App"
            case .calendar, .photos, .contacts: return "Full Access"
            default: return "Allow"
            }
        case .limited: return service == .calendar ? "Add Events Only" : "Limited Access"
        case .once: return "Allow Once"
        case .always: return "Always"
        case .approximate: return "Approximate Location"
        case .provisional: return "Provisional"
        }
    }

    var status: String {
        switch value {
        case .undetermined: return "Not Set"
        case .denied: return "Denied"
        case .granted:
            switch service {
            case .location, .calendar, .photos, .contacts: return title
            default: return "Allowed"
            }
        case .once: return "Once"
        case .approximate: return "Approximate"
        default: return title
        }
    }

    func action(on surface: Geometry) -> Action {
        Action("permission", ["name": service.rawValue, "value": value.rawValue], surface)
    }
}

struct PermissionReport: Equatable {
    let states: [SimulatedPermission: PermissionValue]
    let waiting: Set<SimulatedPermission>
    let policy: String
    let locationServices: LocationFlag

    init?(_ reply: JSON, on surface: Geometry) {
        guard (try? Geometry(reply)) == surface, let raw = reply["states"] as? JSON,
              let requests = reply["waiting"] as? [String], let next = reply["next"] as? String,
              let policy = PermissionValue(rawValue: next)?.requestPolicy else { return nil }
        var states: [SimulatedPermission: PermissionValue] = [:]
        for service in SimulatedPermission.allCases where raw[service.rawValue] != nil {
            guard let value = raw[service.rawValue] as? String, let level = PermissionValue(rawValue: value),
                  service.options.contains(level) else { return nil }
            states[service] = level
        }
        guard !states.isEmpty else { return nil }
        var waiting = Set<SimulatedPermission>()
        for request in requests {
            guard let service = SimulatedPermission(rawValue: request), states[service] != nil,
                  waiting.insert(service).inserted else { return nil }
        }
        self.states = states
        self.waiting = waiting
        self.policy = policy
        locationServices = LocationFlag(reply["locationServicesEnabled"])
    }
}

// Each row describes the most recent observation. Only the named choice is
// submitted. There is no shortcut that could grant access to every service.
@MainActor
final class PermissionMenu {
    let menu = NSMenu(title: "Simulated Permissions")
    let entry = NSMenuItem(title: "Simulated Permissions", action: nil, keyEquivalent: "")
    private let policy = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var rows: [SimulatedPermission: NSMenuItem] = [:]
    private var items: [NSMenuItem] = []

    init(target: AnyObject, action: Selector) {
        entry.submenu = menu
        entry.setAccessibilityLabel(entry.title)
        entry.toolTip = "Changes affect only this app instance. Some apps check again on returning to the foreground."
        menu.addItem(policy)
        menu.addItem(.separator())
        for service in SimulatedPermission.allCases {
            let row = menu.addItem(withTitle: service.title, action: nil, keyEquivalent: "")
            let options = NSMenu(title: service.title)
            row.submenu = options
            rows[service] = row
            for value in service.options {
                if value == .undetermined { options.addItem(.separator()) }
                let choice = PermissionChoice(service: service, value: value)
                let item = options.addItem(withTitle: choice.title, action: action, keyEquivalent: "")
                item.target = target
                item.representedObject = choice
                item.setAccessibilityLabel("\(service.title), \(choice.title)")
                if value == .undetermined {
                    item.toolTip = "Clear this decision. The next request follows the simulated request policy."
                } else if value == .once {
                    item.toolTip = "Allow access until this simulated app exits."
                }
                items.append(item)
            }
        }
    }

    // Keep the tracked menu stable while the user is choosing an option.
    private func label(_ item: NSMenuItem, _ title: String) {
        guard item.title != title else { return }
        item.title = title
        item.setAccessibilityLabel(title)
    }

    func update(_ device: DeviceState, commands: Set<String>, connected: Bool, canDrive: Bool) {
        let report = connected ? device.permissions : nil
        entry.isHidden = connected && !commands.contains("permissions")
        let count = report?.waiting.count ?? 0
        label(entry, count == 0 ? "Simulated Permissions" : "Simulated Permissions (\(count) Pending)")
        if let report {
            label(policy, "New Requests · \(report.policy)")
        } else {
            label(policy, connected && device.readingPermissions ? "Checking Permissions…" : "Permissions Unavailable")
        }
        for (service, row) in rows {
            let status: String
            if device.changingPermission?.service == service {
                status = "Updating…"
            } else if let value = report?.states[service] {
                let current = PermissionChoice(service: service, value: value).status
                status = report?.waiting.contains(service) == true ? "Pending · \(current)" : current
            } else {
                status = "Unavailable"
            }
            label(row, "\(service.title) · \(status)")
        }
        for item in items {
            guard let choice = item.representedObject as? PermissionChoice else { continue }
            let selected = report?.states[choice.service] == choice.value
            let checked = selected && device.changingPermission?.service != choice.service
            let enabled = device.available(choice, commands: commands, canDrive: connected && canDrive)
            if (item.state == .on) != checked { item.state = checked ? .on : .off }
            if item.isEnabled != enabled { item.isEnabled = enabled }
        }
    }
}
