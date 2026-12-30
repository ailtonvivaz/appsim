import AppKit

// Only a sanitized match and an optional opaque action target may leave
// the observation queue. Never expose a node index or app text to the UI.
struct InspectionResult {
    let inspection: Inspection
    let slider: InspectedSlider?

    init(_ inspection: Inspection, slider: InspectedSlider? = nil) {
        self.inspection = inspection
        self.slider = slider
    }
}

struct SliderSelection {
    static let duration: TimeInterval = 8
    let slider: InspectedSlider
    let epoch: UInt64
    private let deadline: ContinuousClock.Instant

    init(_ slider: InspectedSlider, epoch: UInt64, from start: ContinuousClock.Instant = .now) {
        self.slider = slider
        self.epoch = epoch
        deadline = start + .seconds(Self.duration)
    }

    func valid(on geometry: Geometry, epoch: UInt64, commands: Set<String>, canDrive: Bool,
               at instant: ContinuousClock.Instant = .now) -> Bool {
        instant < deadline && self.epoch == epoch && slider.geometry == geometry &&
            InspectedSlider.available(in: commands, canDrive: canDrive)
    }
}

struct InspectedSlider: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Direction: String, CaseIterable { case increment, decrement }
    let point: CGPoint
    let geometry: Geometry
    private let match: Inspection
    private let token: String
    var description: String { "Inspected slider" }
    var debugDescription: String { description }

    static func supported(by hello: JSON) -> Bool {
        guard let commands = hello["commands"] as? [String],
              (hello["fidelity"] as? JSON)?["adjust"] as? String == "simulated" else { return false }
        return available(in: Set(commands), canDrive: boolean(hello["can_drive"]) == true)
    }

    static func available(in commands: Set<String>, canDrive: Bool) -> Bool {
        canDrive && commands.isSuperset(of: ["adjust", "tree", "hit_test"])
    }

    fileprivate init?(_ match: Inspection, reply: JSON, nodes: NSArray, index: Int,
                      point: CGPoint, geometry: Geometry) {
        func inactive(_ value: Any?) -> Bool { value == nil || boolean(value) == false }
        guard case .match(.slider, _, _) = match, nodes.count <= 4096,
              inactive(reply["transitioning"]), inactive(reply["scrolling"]),
              let node = nodes[index] as? NSDictionary,
              node["webView"] == nil, node["transitioning"] == nil,
              ["secure", "disabled", "covered", "web", "offscreen", "scrolling"].allSatisfy({ inactive(node[$0]) }),
              let token = node["adjustment"] as? String, hexID(token, 64) else { return nil }
        // A token shared by two nodes cannot identify one recipient.
        for i in 0..<nodes.count where i != index {
            guard let other = nodes[i] as? NSDictionary, other["adjustment"] as? String != token,
                  inactive(other["scrolling"]), other["transitioning"] == nil else { return nil }
        }
        self.match = match
        self.token = token
        self.point = point
        self.geometry = geometry
    }

    var query: JSON { ["x": point.x, "y": point.y, "revision": geometry.revision] }

    func arguments(_ direction: Direction) -> JSON {
        var args = query
        args["direction"] = direction.rawValue
        args["target"] = token
        return args
    }
}

enum Inspection: Equatable {
    enum Role: String {
        case button, link, textField, searchField, header, image, slider, text, other
        case toggle = "switch"

        var title: String {
            switch self {
            case .button: return "Button"
            case .link: return "Link"
            case .textField: return "Text field"
            case .searchField: return "Search field"
            case .header: return "Heading"
            case .image: return "Image"
            case .slider: return "Slider"
            case .text: return "Text"
            case .toggle: return "Switch"
            case .other: return "Element"
            }
        }
    }

    case match(role: Role, grouped: Bool, frame: CGRect)
    case ambiguous, none, partial, unavailable, stale

    var title: String {
        switch self {
        case let .match(role, grouped, _): return grouped ? "\(role.title) · grouped" : role.title
        case .ambiguous: return "Ambiguous match"
        case .none: return "No accessible element"
        case .partial: return "Incomplete tree"
        case .unavailable: return "Inspection unavailable"
        case .stale: return "Screen changed"
        }
    }

    private static func integer(_ raw: Any?) -> UInt64? {
        guard let value = number(raw), !CFNumberIsFloatType(value) else { return nil }
        return value as? UInt64
    }

    static func parse(_ reply: JSON, at point: CGPoint, on expected: Geometry,
                      canAdjust: Bool = false) -> InspectionResult {
        guard let geometry = try? Geometry(reply),
              let surface = reply["geometry"] as? JSON, integer(surface["revision"]) == expected.revision,
              geometry.hasSameCoordinates(as: expected),
              CGRect(origin: .zero, size: expected.size).contains(point) else { return .init(.stale) }
        guard let revision = reply["revision"] as? String, hexID(revision, 64),
              let sequence = integer(reply["sequence"]), sequence > 0, reply["unchanged"] == nil,
              let partial = boolean(reply["partial"]), partial || reply["web"] == nil,
              let nodes = reply["nodes"] as? NSArray,
              let hit = reply["hit"] as? JSON, let kind = hit["kind"] as? String,
              partial == (kind == "partial") else { return .init(.unavailable) }
        switch (kind, hit.count) {
        case ("ambiguous", 1): return .init(.ambiguous)
        case ("none", 1): return .init(.none)
        case ("partial", 1): return .init(.partial)
        case ("exact", 2), ("grouped", 2): break
        default: return .init(.unavailable)
        }
        guard let index = integer(hit["index"]), index < UInt64(nodes.count),
              let node = nodes[Int(index)] as? NSDictionary,
              let role = node["role"] as? String, role != "container",
              node["web"] == nil || boolean(node["web"]) == false,
              node["offscreen"] == nil || boolean(node["offscreen"]) == false,
              node["secure"] == nil || boolean(node["secure"]) != nil,
              let raw = node["frame"] as? [Any], raw.count == 4 else { return .init(.unavailable) }
        let values = raw.compactMap { number($0)?.doubleValue }
        guard values.count == 4, values.allSatisfy(\.isFinite),
              values[2] > 0, values[3] > 0 else { return .init(.unavailable) }
        let frame = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        // A covered center does not rule out an exposed point on the same leaf.
        guard frame.maxX.isFinite, frame.maxY.isFinite, frame.contains(point) else { return .init(.unavailable) }
        let match = Inspection.match(role: Role(rawValue: role) ?? .other, grouped: kind == "grouped", frame: frame)
        guard canAdjust, geometry == expected else { return .init(match) }
        let slider = InspectedSlider(match, reply: reply, nodes: nodes, index: Int(index),
                                     point: point, geometry: geometry)
        return .init(match, slider: slider)
    }

    func projected(in projection: Projection) -> CGRect? {
        guard case .match(_, _, let frame) = self, projection.scale > 0 else { return nil }
        let visible = frame.intersection(CGRect(origin: .zero, size: projection.size))
        guard !visible.isEmpty else { return nil }
        return CGRect(x: projection.rect.minX + visible.minX * projection.scale,
                      y: projection.rect.minY + visible.minY * projection.scale,
                      width: visible.width * projection.scale, height: visible.height * projection.scale)
    }
}

// This view is a sibling of the video layer. It cannot consume a gesture,
// enter a saved image or change the buffers passed to the movie writer.
final class InspectionHighlight: NSView {
    private(set) var rect: CGRect?
    private var viewport = CGRect.zero
    private var radius: CGFloat = 0
    private var grouped = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ inspection: Inspection?, in projection: Projection, radius: CGFloat) {
        rect = inspection?.projected(in: projection)
        isHidden = rect == nil
        guard case .match(_, let grouped, _) = inspection else { return }
        self.grouped = grouped
        viewport = projection.rect
        self.radius = radius
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let rect else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: viewport, xRadius: radius, yRadius: radius).addClip()
        let inset = min(1.5, rect.width / 4, rect.height / 4)
        let box = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: 4, yRadius: 4)
        let color = grouped ? NSColor.systemOrange : NSColor.systemCyan
        color.withAlphaComponent(0.12).setFill()
        box.fill()
        if grouped { box.setLineDash([5, 3], count: 2, phase: 0) }
        NSColor.black.withAlphaComponent(0.8).setStroke()
        box.lineWidth = 4
        box.stroke()
        color.setStroke()
        box.lineWidth = 2
        box.stroke()
    }
}
