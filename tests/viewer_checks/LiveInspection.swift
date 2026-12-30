import AppKit
import Darwin

private enum Failure: String, Error {
    case bootstrap, stream, capability, event, match, projection, disclosure, stale, shutdown
}

// Drive the real view offscreen. No window, global events, or pasteboard.
@MainActor
private final class InspectionCheck {
    private let session: Session
    private let phone: PhoneView
    private var rendered: DisplayedScreen?
    private var failed = false
    private var zoom: CGFloat = 0.75
    private let side: CGFloat = 32

    init(_ endpoint: Endpoint) {
        session = Session(endpoint)
        phone = PhoneView(session: session)
    }

    private func wait(_ reason: Failure, seconds: Double = 4, until ready: () -> Bool) throws {
        let deadline = now() + seconds
        while !ready() {
            if failed && reason != .shutdown { throw Failure.stream }
            guard now() < deadline else { throw reason }
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
    }

    // The viewer has 22-point margins and a 30-point toolbar. Use a
    // letterboxed canvas to catch both missed offsets and scale errors.
    private func resize(_ size: CGSize, zoom: CGFloat) {
        self.zoom = zoom
        phone.frame = CGRect(x: 0, y: 0, width: size.width * zoom + 44 + 2 * side,
                             height: size.height * zoom + 74)
        phone.layoutSubtreeIfNeeded()
    }

    private func project(_ point: CGPoint) -> CGPoint {
        CGPoint(x: 22 + side + point.x * zoom, y: 52 + point.y * zoom)
    }

    private func inspect(_ point: CGPoint) throws {
        let location = phone.convert(project(point), to: nil)
        for down in [true, false] {
            // Release Option first. The mouse-up still belongs to inspection.
            guard let event = NSEvent.mouseEvent(with: down ? .leftMouseDown : .leftMouseUp,
                location: location, modifierFlags: down ? [.option] : [], timestamp: now(),
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
            else { throw Failure.event }
            if down { phone.mouseDown(with: event) }
            else { phone.mouseUp(with: event) }
        }
    }

    private func verifyBox(_ frame: CGRect) throws {
        let expected = CGRect(origin: project(frame.origin),
                              size: CGSize(width: frame.width * zoom, height: frame.height * zoom))
        guard phone.inspectionRect == expected else { throw Failure.projection }
    }

    private func match(_ role: Inspection.Role, grouped: Bool, frame: CGRect, framed: Bool = true) throws {
        let expected = Inspection.match(role: role, grouped: grouped, frame: frame)
        try wait(.match) { phone.inspection == expected }
        if framed { try verifyBox(frame) }
        else if phone.inspectionRect != nil { throw Failure.projection }
        var strings: [String] = []
        for view in phone.subviews {
            if let field = view as? NSTextField { strings.append(field.stringValue) }
            if let help = view.toolTip { strings.append(help) }
        }
        guard strings.contains(expected.title) else { throw Failure.match }
        let visible = strings.joined(separator: " ").lowercased()
        let forbidden = ["canary", "password", "secret", "adjust count", "adjustable-row", "rename group"]
        guard !forbidden.contains(where: visible.contains) else { throw Failure.disclosure }
    }

    private func adjust(_ mode: String, driver: Bool) throws {
        let virtual = mode == "decrement"
        let box = CGRect(x: virtual ? 142 : 16, y: 265, width: 118, height: 96)
        let disabled = CGRect(x: 268, y: 265, width: 118, height: 96)
        let minus = phone.decrementInspected, plus = phone.incrementInspected
        func unavailable() -> Bool {
            minus.isHidden && plus.isHidden && !minus.isEnabled && !plus.isEnabled
        }
        guard unavailable() else { throw Failure.capability }
        try inspect(CGPoint(x: disabled.midX, y: disabled.midY))
        // The disabled tile remains in the tree but does not receive hits.
        try wait(.match) { phone.inspection == Inspection.none }
        guard unavailable() else { throw Failure.capability }
        try inspect(CGPoint(x: box.midX, y: box.midY))
        try match(.slider, grouped: virtual, frame: box)
        guard driver else {
            guard unavailable() else { throw Failure.capability }
            return
        }
        phone.layoutSubtreeIfNeeded()
        guard !plus.isHidden, !minus.isHidden, plus.isEnabled, minus.isEnabled,
              !plus.frame.intersects(minus.frame), phone.bounds.contains(plus.frame),
              phone.bounds.contains(minus.frame), plus.frame.maxY <= 52, minus.frame.maxY <= 52
        else { throw Failure.projection }
        let button = virtual ? minus : plus
        // This is a local action on a view without a window. No desktop event
        // is posted, even when exercising a duplicate action on the old button.
        guard button.sendAction(button.action, to: button.target), unavailable(),
              phone.inspection == nil else { throw Failure.event }
        _ = button.sendAction(button.action, to: button.target)
        try wait(.event) {
            self.phone.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
                .contains("Adjustment sent")
        }
        guard unavailable(), phone.window == nil else { throw Failure.stale }
    }

    func run(driver: Bool, adjustment: String?) throws {
        session.start(present: { [self] picture, screen in
            if rendered == screen { return .accepted }
            let result = phone.present(picture, screen)
            if result == .accepted {
                rendered = screen
                resize(screen.geometry.size, zoom: zoom)
            }
            return result
        }, status: { [self] message in
            phone.reconnecting(message)
            failed = true
        }, failed: { [self] in failed = true })
        try wait(.stream, seconds: 10) { rendered != nil }
        guard let screen = rendered, screen.commands.contains("hit_test"),
              session.canDrive == driver, phone.window == nil else { throw Failure.capability }

        if let adjustment {
            guard screen.commands.contains("adjust") == driver else { throw Failure.capability }
            try adjust(adjustment, driver: driver)
            return
        }
        let button = CGRect(x: 44, y: 216, width: 280, height: 44)
        let buttonPoint = CGPoint(x: button.midX, y: button.midY)
        try inspect(buttonPoint)
        try match(.button, grouped: false, frame: button)
        resize(screen.geometry.size, zoom: 1)
        try verifyBox(button)

        // Supersede an outstanding request. The right button belongs to
        // one public row and must never become a separate result.
        try inspect(CGPoint(x: 184, y: 164))
        try inspect(CGPoint(x: 180, y: 552))
        try match(.slider, grouped: true, frame: CGRect(x: 24, y: 528, width: 208, height: 48))
        try inspect(CGPoint(x: 184, y: 164))
        try match(.textField, grouped: false, frame: CGRect(x: 44, y: 142, width: 280, height: 44))
        // A visible container's gutter is not itself an accessible leaf.
        try inspect(CGPoint(x: 30, y: 200))
        try wait(.match) { phone.inspection == Inspection.none }
        guard phone.inspectionRect == nil else { throw Failure.projection }

        phone.toggleFrame(NSMenuItem())
        phone.layoutSubtreeIfNeeded()
        try inspect(buttonPoint)
        try match(.button, grouped: false, frame: button, framed: false)

        // A reply already queued on the observation channel must not
        // restore a highlight after disconnecting from the display.
        try inspect(CGPoint(x: 180, y: 552))
        phone.reconnecting("Reconnecting…")
        let deadline = now() + NSEvent.doubleClickInterval + 0.12
        try wait(.stale, seconds: NSEvent.doubleClickInterval + 1) { now() >= deadline }
        guard phone.inspection == nil, phone.inspectionRect == nil, phone.window == nil
        else { throw Failure.stale }
    }

    func close() throws {
        var done = false
        session.close { done = true }
        try wait(.shutdown) { done }
    }
}

@main
private enum LiveInspection {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            let args = CommandLine.arguments
            guard (3...4).contains(args.count), args[1].hasPrefix("/"),
                  ["driver", "observer"].contains(args[2]),
                  args.count == 3 || ["increment", "decrement"].contains(args[3])
            else { throw Failure.bootstrap }
            let life = Lifetime()
            let line = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
            let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]), grant: try Grant.parse(line), life: life)
            let check = InspectionCheck(endpoint)
            do { try check.run(driver: args[2] == "driver", adjustment: args.count == 4 ? args[3] : nil) }
            catch { try? check.close(); throw error }
            try check.close()
            print("Offscreen inspection checks passed")
        } catch {
            let reason = (error as? Failure)?.rawValue ?? "bridge"
            fputs("Inspection check failed during \(reason).\n", stderr)
            exit(3)
        }
    }
}
