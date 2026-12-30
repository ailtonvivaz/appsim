import AppKit
import Darwin

private enum Failure: String, Error {
    case bootstrap, stream, capability, event, observation, contact, drag, cancel, shutdown
}

// Construct local events and call the view directly. There is no NSApplication,
// window, event posting, system keyboard or pasteboard in this process.
@MainActor
private final class ClickCheck {
    private let session: Session
    private let phone: PhoneView
    private let probe: Connection
    private let live: Bool
    private var rendered: DisplayedScreen?
    private var failed = false

    init(_ endpoint: Endpoint, live: Bool) throws {
        session = Session(endpoint)
        self.live = live
        phone = live ? PhoneView(session: session) : PhoneView(session: session, livePointerEnabled: false)
        probe = try Connection(endpoint)
        let surface = try probe.geometry()
        // At one point per point the app starts inside the viewer's margins.
        phone.frame = NSRect(x: 0, y: 0, width: surface.size.width + 44, height: surface.size.height + 74)
        guard phone.window == nil else { throw Failure.bootstrap }
        let older: Set<String> = ["type"]
        guard EditingKey.selectAll.action(on: surface, commands: older) == nil,
              EditingKey.enter.action(on: surface, commands: older)?.args["text"] as? String == "\n",
              EditingKey.backspace.action(on: surface, commands: older)?.args["text"] as? String == "\u{8}"
        else { throw Failure.capability }
        for key in [EditingKey.enter, .selectAll, .backspace] {
            guard let action = key.action(on: surface, commands: probe.commands), action.name == "key",
                  action.args["key"] as? String == key.rawValue,
                  action.args["revision"] as? UInt64 == surface.revision else { throw Failure.capability }
        }
    }

    private func wait(_ reason: Failure, seconds: Double = 5, until ready: () throws -> Bool) throws {
        let deadline = now() + seconds
        while try !ready() {
            if failed && reason != .shutdown { throw Failure.stream }
            guard now() < deadline else { throw reason }
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
    }

    private func label(_ name: String) throws -> String? {
        let nodes = try probe.pipe.request("tree")["nodes"] as? [JSON]
        return nodes?.first { $0["id"] as? String == name }?["label"] as? String
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ count: Int, _ time: Double) throws {
        let viewPoint = CGPoint(x: point.x + 22, y: point.y + 52)
        let location = phone.convert(viewPoint, to: nil)
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: time, windowNumber: 0, context: nil, eventNumber: count, clickCount: count, pressure: 1)
        else { throw Failure.event }
        switch type {
        case .leftMouseDown: phone.mouseDown(with: event)
        case .leftMouseDragged: phone.mouseDragged(with: event)
        case .leftMouseUp: phone.mouseUp(with: event)
        default: throw Failure.event
        }
    }

    private func click(_ point: CGPoint, count: Int = 1) throws {
        let time = now()
        try mouse(.leftMouseDown, point, count, time)
        try mouse(.leftMouseUp, point, count, time + 0.005)
    }

    private func key(_ characters: String, code: UInt16 = 0, shortcut: Bool = false) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shortcut ? [.command] : [], timestamp: now(), windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        else { throw Failure.event }
        if shortcut {
            guard phone.performKeyEquivalent(with: event) else { throw Failure.event }
        } else {
            phone.keyDown(with: event)
        }
    }

    func run(_ mode: String, point: CGPoint) throws {
        session.start(present: { [self] picture, screen in
            // Offscreen views have no compositor. Drain subsequent frames.
            if rendered == screen { return .accepted }
            let result = phone.present(picture, screen)
            if result == .accepted {
                rendered = screen
                phone.layoutSubtreeIfNeeded()
            }
            return result
        }, status: { [self] message in
            phone.reconnecting(message)
            failed = true
        }, failed: { [self] in failed = true })
        try wait(.stream, seconds: 10) { rendered != nil }
        guard let current = rendered, current.commands.contains(live ? "pointer" : "double_tap"), session.canDrive else {
            throw Failure.capability
        }
        switch mode {
        case "rapid":
            // Independent first clicks should each reach the button once.
            for _ in 0..<3 { try click(point) }
            try wait(.observation) { try label("count") == "3" }
        case "press", "edge", "interrupt":
            try mouse(.leftMouseDown, point, 1, now())
            // Observe UIKit before releasing the mouse. A completed-tap
            // implementation cannot satisfy this check.
            try wait(.contact) { try label("delayed") == "began" }
            if mode == "press" {
                try mouse(.leftMouseUp, point, 1, now())
                try wait(.observation) { try label("delayed") == "ended" }
            } else {
                if mode == "edge" {
                    try mouse(.leftMouseDragged, CGPoint(x: -8, y: point.y), 1, now())
                } else {
                    phone.reconnecting("Reconnecting…")
                }
                try wait(.cancel) { try label("delayed") == "canceled" }
                // A late physical release must never finish a canceled touch.
                try mouse(.leftMouseUp, point, 1, now())
            }
        case "scroll":
            guard try label("scroll-state") == "top" else { throw Failure.drag }
            try mouse(.leftMouseDown, CGPoint(x: point.x, y: point.y + 82), 1, now())
            // Synchronous events prevent the first move's main-queue reply
            // from running during the burst. Only the last sample can follow.
            for offset in stride(from: 60, through: -68, by: -2) {
                try mouse(.leftMouseDragged, CGPoint(x: point.x, y: point.y + CGFloat(offset)), 1, now())
            }
            try wait(.drag) { try label("scroll-state") == "scrolled" }
            try mouse(.leftMouseUp, CGPoint(x: point.x, y: point.y - 80), 1, now())
        case "hold":
            try mouse(.leftMouseDown, point, 1, now())
            // Keep the pointer down across one stationary renewal.
            let release = now() + 3.4
            try wait(.contact) { now() >= release }
            try mouse(.leftMouseUp, point, 1, now())
            try wait(.observation) { try label("motion") == "swipes 0 holds 1" }
        case "double":
            try click(point)
            try click(point, count: 2)
            try wait(.observation) { try label("gestures") == "double 1" }
        case "single":
            try click(point)
            try wait(.observation) { try probe.pipe.request("look")["keyboardUp"] as? Bool == true }
        case "drag":
            let start = CGPoint(x: point.x - 95, y: point.y), end = CGPoint(x: point.x + 95, y: point.y)
            try click(start)
            let time = now() + 0.01
            try mouse(.leftMouseDown, start, 2, time)
            try mouse(.leftMouseDragged, end, 2, time + 0.20)
            try mouse(.leftMouseUp, end, 2, time + 0.26)
            try wait(.observation) { try label("motion") == "swipes 1 holds 0" }
        case "reconnect":
            try click(point)
            phone.reconnecting("Reconnecting…")
        case "stale":
            try click(point)
            current.subscription.discardQueuedInput()
            try key("a")
            try key("bc")
        case "focus":
            try click(point)
            try key("fresh")
            try wait(.observation) { try label("mirror") == "fresh" }
        case "keys":
            try click(point)
            try key("a", shortcut: true)
            try key("Renée👩🏽‍💻")
            try key("\u{7f}", code: 51)
            try key("\r", code: 36)
            try wait(.observation) { try label("callbacks") == "returns 1 submits 1" }
        case "notes":
            try click(point)
            try key("first")
            try key("\r", code: 36)
            try key("last")
            try wait(.observation) { try label("echo") == "first↵last" }
        default: throw Failure.bootstrap
        }
        // Keep the run loop alive long enough to expose a stray first tap.
        let end = now() + NSEvent.doubleClickInterval + 0.12
        try wait(.observation, seconds: NSEvent.doubleClickInterval + 1) { now() >= end }
        guard phone.window == nil else { throw Failure.event }
    }

    func close() throws {
        var done = false
        session.close { done = true }
        try wait(.shutdown, seconds: 4) { done }
    }
}

@main
private enum LiveClicks {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            let args = CommandLine.arguments
            guard args.count == 6, args[1].hasPrefix("/"), ["live", "fallback"].contains(args[5]),
                  let x = Double(args[3]), let y = Double(args[4]),
                  x.isFinite, y.isFinite else { throw Failure.bootstrap }
            let life = Lifetime()
            let data = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
            let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]), grant: try Grant.parse(data), life: life)
            let check = try ClickCheck(endpoint, live: args[5] == "live")
            do { try check.run(args[2], point: CGPoint(x: x, y: y)) }
            catch { try? check.close(); throw error }
            try check.close()
            print("Local click and key checks passed")
        } catch {
            let reason = (error as? Failure)?.rawValue ?? "bridge"
            fputs("Viewer input check failed during \(reason).\n", stderr)
            exit(3)
        }
    }
}
