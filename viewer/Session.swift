import Foundation

extension Geometry {
    // A change in status bar visibility can arrive without a coordinate
    // change. Screenshots and menu observations still compare full geometry.
    func hasSameCoordinates(as other: Geometry) -> Bool {
        revision == other.revision && size == other.size
    }
}

struct Action: CustomStringConvertible, CustomDebugStringConvertible {
    let name: String
    let args: JSON
    let geometry: Geometry
    let slider: InspectedSlider?
    var description: String { "Action(\(name))" }
    var debugDescription: String { description }

    init(_ name: String, _ args: JSON, _ geometry: Geometry) {
        self.name = name
        self.geometry = geometry
        slider = nil
        var payload = args
        if ["touch", "double_tap", "swipe", "long_press", "multi_touch", "type", "key", "pointer"].contains(name) {
            payload["revision"] = geometry.revision
        }
        self.args = payload
    }

    init(adjusting slider: InspectedSlider, direction: InspectedSlider.Direction) {
        self.slider = slider
        name = "adjust"
        args = slider.arguments(direction)
        geometry = slider.geometry
    }
}

// A key or text batch must not overtake a click, selection or edit that
// failed to reach the app. A new deliberate click starts a fresh chain.
struct EditStep {
    let id = UUID()
    let after: UUID?
}

enum DisplayResult { case accepted, busy, failed }

// Invalidated by the video queue before waiting for input or the main thread.
// The old stream may have exactly the same size and revision as a new one.
final class Subscription: Equatable {
    private let lock = NSLock()
    private var connected = true
    private var epoch: UInt64 = 0
    private var nextRead = now() + 0.5
    private var reading = false
    private var observed: Geometry?
    var active: Bool { lock.withLock { connected } }
    func invalidate() { lock.withLock { connected = false } }
    // The control pipe can fail while the video connection stays healthy.
    // Drop the old queue without disabling subsequent deliberate actions.
    var inputEpoch: UInt64 { lock.withLock { epoch } }
    func accepts(_ captured: UInt64) -> Bool { lock.withLock { connected && captured == epoch } }
    func discardQueuedInput() { lock.withLock { epoch &+= 1 } }

    // A frame consumes at most one finished probe. A clock-enabled stream
    // has its own periodic probe, including when there are no new frames.
    func pollGeometry(requestIfDue: Bool = true) -> (value: Geometry?, request: Bool) {
        lock.withLock {
            defer { observed = nil }
            let request = requestIfDue && connected && !reading && now() >= nextRead
            if request { reading = true }
            return (connected ? observed : nil, request)
        }
    }

    func finishGeometryRead(_ geometry: Geometry?) {
        lock.withLock {
            if connected { observed = geometry }
            reading = false
            nextRead = now() + 0.5
        }
    }
    static func == (lhs: Subscription, rhs: Subscription) -> Bool { lhs === rhs }
}

struct DisplayedScreen: Equatable {
    let subscription: Subscription
    var geometry: Geometry
    let scale: Int
    let build: String
    let commands: Set<String>
    let editKeys: Set<EditingKey>
    let orientations: Set<ScreenOrientation>
    let locationSupport: LocationFlag
    let canCapture: Bool

    var rotation: ScreenRotation { ScreenRotation(on: geometry, supported: orientations) }

    init(_ stream: Connection, _ geometry: Geometry, _ scale: Int, subscription: Subscription = Subscription()) {
        self.subscription = subscription
        self.geometry = geometry
        self.scale = scale
        build = stream.build
        commands = stream.commands
        editKeys = stream.editKeys
        orientations = stream.orientations
        locationSupport = stream.locationSupport
        canCapture = stream.supportsCapture(at: scale)
    }
}

private extension Connection {
    // A second client may change services while the sheet is open. The
    // permissions response already includes the geometry needed for input.
    func geometry(before action: Action, on screen: DisplayedScreen) throws -> Geometry {
        if action.name == "adjust" {
            guard let slider = action.slider, slider.geometry == screen.geometry,
                  InspectedSlider.available(in: screen.commands.intersection(commands),
                                             canDrive: pipe.endpoint.life.canDrive)
            else { throw ViewerError.rejected("unsupported") }
            // Revalidate before reserving a fresh ticket. A new observation
            // may veto the edit, but can never substitute another target.
            let reply = try pipe.request("hit_test", args: slider.query)
            let fresh = Inspection.parse(reply, at: slider.point, on: slider.geometry, canAdjust: true)
            guard fresh.slider == slider else { throw ViewerError.rejected("stale_target") }
            return slider.geometry
        }
        if let group = PreferenceGroup(rawValue: action.name) {
            let shared = screen.commands.intersection(commands)
            guard group.available(in: shared), let choice = PreferenceChoice(action: action)
            else { throw ViewerError.rejected("unsupported") }
            let reply = try pipe.request("look")
            let current = try Geometry(reply)
            guard let status = PreferenceStatus.read(reply, on: current, commands: shared)[choice.preference]
            else { throw ViewerError.rejected("unsupported") }
            // A different driver might have selected this override while
            // our menu was open. No ticket is needed for a no-op.
            guard status.value != choice.value else { throw ViewerError.rejected("already_selected") }
            return current
        }
        guard action.name == "location" else { return try geometry() }
        guard locationSupport == screen.locationSupport else { throw ViewerError.rejected("unsupported") }
        guard locationSupport == .on else { return try geometry() }
        guard commands.contains("permissions") else { throw ViewerError.rejected("unsupported") }
        let reply = try pipe.request("permissions")
        let current = try Geometry(reply)
        let change = boolean(action.args["enabled"]).map(SimulationChange.services) ?? .coordinates
        guard change.permitsLocation(PermissionReport(reply, on: current), support: locationSupport)
        else { throw ViewerError.rejected("unsupported") }
        return current
    }
}

// Video never queues behind typing or a gesture. The view consumes one
// frame at a time and all user actions share one ordered control channel.
final class Session {
    private let endpoint: Endpoint
    private let video = DispatchQueue(label: "appsim.viewer.video", qos: .userInteractive)
    private let input = DispatchQueue(label: "appsim.viewer.input", qos: .userInitiated)
    private let exports = DispatchQueue(label: "appsim.viewer.export", qos: .userInitiated)
    private let observations = DispatchQueue(label: "appsim.viewer.observations", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 8)
    private var control: Connection? // input queue only
    private var build: String? // input queue only
    private var confirmedEdit: UUID? // input queue only

    init(_ endpoint: Endpoint) { self.endpoint = endpoint }

    var canDrive: Bool { endpoint.life.canDrive }

    func check() throws {
        var ceiling = 3
        var fingerprint: String?
        var stage = "connection"
        while ceiling > 0 && endpoint.life.running {
            var tryingVideo = false
            do {
                stage = "connection"
                let stream = try Connection(endpoint, expected: fingerprint)
                fingerprint = stream.build
                stage = "surface negotiation"
                let geometry = try stream.geometry()
                let scale = try geometry.selectScale(from: stream.scales, maximum: ceiling)
                let display = DisplayedScreen(stream, geometry, scale)
                ceiling = scale - 1
                tryingVideo = true
                try withExtendedLifetime(stream) {
                    stage = "stream header"
                    try stream.stream(geometry, scale: scale)
                    stage = "first keyframe"
                    let packet = try stream.pipe.reader.frame(first: true)
                    stage = "H.264 decode"
                    let frame = try VideoDecoder().convert(packet, scale: scale)
                    guard frame.pixels == geometry.pixels(scale: scale) else { throw ViewerError.video }
                    print("Decoded H.264 keyframe \(Int(frame.pixels.width)) × \(Int(frame.pixels.height)) at \(scale)x")
                    let ink = StatusInk.visible(frame.ink, on: geometry, framed: true, enabled: true)
                    print("Simulated status indicators: \(ink?.rawValue ?? "hidden")")
                }
                tryingVideo = false
                stage = "PNG verification"
                let image = try capture(display)
                print("Verified PNG \(Int(image.pixels.width)) × \(Int(image.pixels.height)) at \(scale)x in memory")
                return
            } catch {
                guard tryingVideo, Self.retryable(error) else { break }
            }
        }
        throw ViewerError.check(stage)
    }

    private static func retryable(_ error: Error) -> Bool {
        switch error {
        case ViewerError.invalid, ViewerError.stopped: return false
        case ViewerError.rejected(let code):
            return ["busy", "not_ready", "no_surface", "deadline", "capture_failed", "stream_failed",
                    "unsupported", "disconnected"].contains(code)
        default: return true
        }
    }

    private func driver() throws -> Connection {
        if let control { return control }
        let fresh = try Connection(endpoint, expected: build)
        build = fresh.build
        control = fresh
        return fresh
    }

    // Always called on the input queue, sharing its existing control pipe.
    private func readGeometry(_ subscription: Subscription, status: ((Geometry, Subscription) -> Void)? = nil) {
        guard endpoint.life.running, subscription.active else { return }
        do {
            let fresh = try driver().geometry()
            subscription.finishGeometryRead(fresh)
            if let status {
                DispatchQueue.main.async {
                    guard self.endpoint.life.running, subscription.active else { return }
                    status(fresh, subscription)
                }
            }
        } catch ViewerError.rejected {
            subscription.finishGeometryRead(nil)
        } catch {
            // Discard an unusable channel and any input bound to it.
            control = nil
            subscription.discardQueuedInput()
            subscription.finishGeometryRead(nil)
        }
    }

    // UI state reads use their own short-lived bridge. The main thread
    // coalesces requests, and no menu waits for a response before opening.
    func observe(_ batch: DeviceState.Batch, on screen: DisplayedScreen,
                 completion: @escaping ([DeviceSetting: String], PermissionReport?,
                                        [DevicePreference: PreferenceStatus]) -> Void) {
        observations.async {
            guard self.endpoint.life.running, screen.subscription.active else { return }
            var values: [DeviceSetting: String] = [:]
            var permissions: PermissionReport?
            var preferences: [DevicePreference: PreferenceStatus] = [:]
            do {
                let source = try Connection(self.endpoint, expected: screen.build)
                for reading in DeviceReading.allCases where batch.readings.contains(reading) {
                    guard self.endpoint.life.running, screen.subscription.active else { return }
                    guard source.commands.contains(reading.rawValue) else { continue }
                    do {
                        let reply = try source.pipe.request(reading.rawValue)
                        values.merge(reading.parse(reply, on: screen.geometry)) { _, new in new }
                        if reading == .look {
                            let shared = screen.commands.intersection(source.commands)
                            preferences = PreferenceStatus.read(reply, on: screen.geometry, commands: shared)
                        }
                    } catch ViewerError.rejected {
                        // A command may be temporarily unavailable, e.g. a
                        // multi-scene app may not support simulated lifecycle.
                        continue
                    }
                }
                if batch.readsPermissions, source.commands.contains("permissions"),
                   self.endpoint.life.running, screen.subscription.active {
                    permissions = PermissionReport(try source.pipe.request("permissions"), on: screen.geometry)
                }
            } catch {
                // A lost bridge invalidates any observations it did not return.
            }
            let result = values, report = permissions, settings = preferences
            // A native menu tracks events in its own run loop mode.
            RunLoop.main.perform(inModes: [.common]) { completion(result, report, settings) }
        }
    }

    // Resolve the index against this very response, away from both the input
    // queue and the main thread. An observer needs no reservation or ticket.
    func inspect(_ point: CGPoint, on screen: DisplayedScreen, before deadline: TimeInterval,
                 completion: @escaping (InspectionResult) -> Void) {
        observations.async {
            func read() throws -> InspectionResult {
                guard self.endpoint.life.running, screen.subscription.active, now() < deadline,
                      screen.commands.contains("hit_test") else { return .init(.unavailable) }
                let source = try Connection(self.endpoint, expected: screen.build)
                guard screen.subscription.active, now() < deadline,
                      source.commands.contains("hit_test") else { return .init(.unavailable) }
                let args: JSON = ["x": point.x, "y": point.y, "revision": screen.geometry.revision]
                let shared = source.commands.intersection(screen.commands)
                let result = Inspection.parse(try source.pipe.request("hit_test", args: args),
                                              at: point, on: screen.geometry,
                                              canAdjust: InspectedSlider.available(in: shared, canDrive: self.canDrive))
                guard screen.subscription.active, now() < deadline,
                      try source.geometry().hasSameCoordinates(as: screen.geometry) else { return .init(.stale) }
                return result
            }
            let result: InspectionResult
            do { result = try autoreleasepool(invoking: read) }
            catch ViewerError.rejected("stale_geometry") { result = .init(.stale) }
            catch { result = .init(.unavailable) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // A shot uses a fresh read-only exchange. Keep its chunks and potentially
    // slow filesystem work off both the interactive and video connections.
    private func capture(_ display: DisplayedScreen) throws -> Screenshot {
        let source = try Connection(endpoint, expected: display.build)
        guard display.canCapture, source.supportsCapture(at: display.scale) else { throw ScreenshotError.invalid }
        guard try source.geometry() == display.geometry else { throw ScreenshotError.stale }
        var chunks = ScreenshotChunks()
        let metadata = try source.pipe.request("shot", args: ["scale": display.scale]) { try chunks.append($0) }
        let shot = try chunks.finish(metadata, geometry: display.geometry, scale: display.scale)
        guard try source.geometry() == display.geometry else { throw ScreenshotError.stale }
        return shot
    }

    func save(_ display: DisplayedScreen, to url: URL, current: @escaping () -> Bool,
              completed: @escaping (String) -> Void) {
        exports.async {
            guard self.endpoint.life.running else { return }
            let message: String
            do {
                let destination = try ScreenshotDestination(url)
                let shot = try self.capture(display)
                try destination.save(shot) {
                    self.endpoint.life.running && display.subscription.active && DispatchQueue.main.sync(execute: current)
                }
                message = "Screenshot saved"
            } catch ScreenshotError.stale {
                message = "Screen changed. Try again."
            } catch ScreenshotError.destination {
                message = "Couldn’t save PNG"
            } catch {
                message = "Couldn’t capture screen"
            }
            if self.endpoint.life.running { DispatchQueue.main.async { completed(message) } }
        }
    }

    func start(synchronizeStatus: ((Geometry, Subscription) -> Void)? = nil,
               present: @escaping (Picture, DisplayedScreen) -> DisplayResult,
               status: @escaping (String) -> Void, failed: @escaping () -> Void) {
        video.async {
            var failures = 0
            var ceiling = 3
            while self.endpoint.life.running {
                var first = true
                var scale: Int?
                let subscription = Subscription()
                let started = now()
                do {
                    let (setup, fingerprint) = try self.input.sync {
                        let driver = try self.driver()
                        return (try driver.geometry(), driver.build)
                    }
                    let stream = try Connection(self.endpoint, expected: fingerprint)
                    defer { subscription.invalidate() }
                    let selected = try setup.selectScale(from: stream.scales, maximum: ceiling)
                    scale = selected
                    try stream.stream(setup, scale: selected)
                    var display = DisplayedScreen(stream, setup, selected, subscription: subscription)
                    let decoder = VideoDecoder()
                    // The encoder suppresses duplicate frames indefinitely.
                    // Coalesce clock reads on the serial control queue. Do
                    // not synthesize video frames or advance time locally.
                    var clock: DispatchSourceTimer?
                    if stream.simulatedClock || setup.statusBarTime != nil {
                        let timer = DispatchSource.makeTimerSource(queue: self.input)
                        timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
                        timer.setEventHandler {
                            self.readGeometry(subscription, status: synchronizeStatus)
                        }
                        timer.resume()
                        clock = timer
                    }
                    defer { clock?.cancel() }
                    while self.endpoint.life.running {
                        try autoreleasepool {
                            let packet = try stream.pipe.reader.frame(first: first)
                            let frame = try decoder.convert(packet, scale: selected)
                            let probe = subscription.pollGeometry(requestIfDue: clock == nil)
                            if frame.pixels != display.geometry.pixels(scale: selected) {
                                guard packet.header.keyframe else { throw ViewerError.video }
                                let fresh = try self.input.sync { try self.driver().geometry() }
                                guard fresh.revision >= display.geometry.revision,
                                      frame.pixels == fresh.pixels(scale: selected) else { throw ViewerError.video }
                                display.geometry = fresh
                                if probe.request { subscription.finishGeometryRead(nil) }
                            } else {
                                if let fresh = probe.value, fresh.revision >= display.geometry.revision,
                                   frame.pixels == fresh.pixels(scale: selected) {
                                    display.geometry = fresh
                                }
                                if probe.request {
                                    self.input.async { self.readGeometry(subscription) }
                                }
                            }
                            let end = now() + 0.4
                            while self.endpoint.life.running {
                                let state = DispatchQueue.main.sync { present(frame, display) }
                                if state == .accepted { break }
                                if state == .failed || now() >= end { throw ViewerError.video }
                                usleep(5_000)
                            }
                            first = false
                        }
                    }
                } catch {
                    guard self.endpoint.life.running else { return }
                    if !Self.retryable(error) { break }
                    if !first && now() - started >= 5 { failures = 0 }
                    failures += 1
                    if failures >= 3 { break }
                    if first, let scale { ceiling = max(1, scale - 1) }
                    DispatchQueue.main.async { status("Reconnecting…") }
                    self.input.sync { self.control = nil }
                    usleep(280_000)
                }
            }
            if self.endpoint.life.running { DispatchQueue.main.async { failed() } }
        }
    }

    func submit(_ action: Action, on display: DisplayedScreen, epoch captured: UInt64? = nil, edit: EditStep? = nil,
                completion: @escaping (String?, Geometry?) -> Void) {
        guard slots.wait(timeout: .now()) == .success else {
            completion("Input queue full", nil)
            return
        }
        let submitted = now()
        let epoch = captured ?? display.subscription.inputEpoch
        input.async {
            defer { self.slots.signal() }
            func report(_ message: String? = nil, _ geometry: Geometry? = nil) {
                DispatchQueue.main.async { completion(message, geometry) }
            }
            func current() -> Bool { self.endpoint.life.running && display.subscription.accepts(epoch) }
            guard current() else { return report("Queued input canceled") }
            guard self.canDrive else { return report("Read-only session") }
            if let previous = edit?.after, self.confirmedEdit != previous {
                return report("Select a text field again")
            }
            guard now() - submitted < 1.0 else { return report("Input expired") }
            do {
                let driver = try self.driver()
                let geometry = try driver.geometry(before: action, on: display)
                guard action.geometry.hasSameCoordinates(as: display.geometry),
                      action.geometry.hasSameCoordinates(as: geometry) else {
                    report("Screen changed", geometry)
                    return
                }
                // A replacement input connection has its own hello. Check
                // both ends before reserving a ticket for a screen turn.
                guard display.rotation.permits(action),
                      ScreenRotation(on: geometry, supported: driver.orientations).permits(action) else {
                    report("Control unavailable")
                    return
                }
                guard now() - submitted < 1.0 else {
                    report("Input expired")
                    return
                }
                let receipt = try driver.send(action.name, args: action.args, before: submitted + 1.0, current: current)
                if receipt == .recovered {
                    display.subscription.discardQueuedInput()
                    self.control = nil
                    report("Input receipt recovered")
                } else {
                    if let edit { self.confirmedEdit = edit.id }
                    report(action.slider == nil ? nil : "Adjustment sent")
                }
            } catch ViewerError.stopped {
                report("Input canceled")
            } catch ViewerError.rejected(let code) {
                if action.slider != nil && ["stale_target", "stale_geometry", "outside_surface"].contains(code) {
                    return report("Inspect the slider again")
                }
                switch code {
                case "no_focus": report("Select a text field first")
                case "busy": report("App busy")
                case "stale_geometry": report("Screen changed")
                case "input_expired": report("Input expired")
                case "already_selected": report("Already selected")
                case "unsupported": report("Control unavailable")
                case "denied":
                    self.endpoint.life.denyInput()
                    report("Read-only session")
                default: report("Input declined")
                }
            } catch {
                display.subscription.discardQueuedInput()
                self.control = nil
                report("Input unconfirmed")
            }
        }
    }

    // Read and write in the same order as touch input. A panel cannot retain
    // a grant after reconnection or send a draft through a replacement driver
    // whose hello no longer advertises the requested feature.
    func perform(_ request: InstanceToolRequest, on screen: DisplayedScreen, sheetEpoch: UInt64, after edit: UUID?,
                 completion: @escaping (InstanceToolResult) -> Void) {
        guard request.allowed(screen.commands, canDrive: canDrive),
              screen.subscription.active, slots.wait(timeout: .now()) == .success else {
            completion(.unavailable)
            return
        }
        let epoch = request.editsField || request.name == "announcements" ? sheetEpoch : screen.subscription.inputEpoch
        // Never capture the draft in a completion queued back to AppKit.
        let requiresDriver = request.requiresDriver
        let expiry = now() + 1.0
        input.async {
            defer { self.slots.signal() }
            func valid() -> Bool {
                self.endpoint.life.running && screen.subscription.accepts(epoch) &&
                    (!requiresDriver || self.canDrive)
            }
            func report(_ result: InstanceToolResult) {
                DispatchQueue.main.async {
                    if case .value = result, !valid() { completion(.unavailable) }
                    else { completion(result) }
                }
            }
            guard valid(), now() < expiry else { return report(.unavailable) }
            if request.editsField, let edit, self.confirmedEdit != edit { return report(.noFocus) }
            do {
                let connection = try self.driver()
                guard connection.build == screen.build, valid(), now() < expiry,
                      request.allowed(connection.commands, canDrive: self.canDrive) else {
                    return report(.unavailable)
                }
                if !request.mutates {
                    let value = try connection.pipe.request(request.name, args: request.args)
                    guard valid() else { return report(.unavailable) }
                    return report(.value(value))
                }
                guard let args = try request.mutationArgs(on: screen.geometry, current: connection.geometry()) else {
                    return report(.screenChanged)
                }
                let receipt = try connection.send(request.name, args: args, before: expiry, current: valid)
                if receipt == .recovered {
                    self.control = nil
                    screen.subscription.discardQueuedInput()
                }
                report(.dispatched)
            } catch ViewerError.rejected(let code) {
                if code == "denied" { self.endpoint.life.denyInput() }
                if code == "stale_geometry" { return report(.screenChanged) }
                if request.editsField && code == "no_focus" { return report(.noFocus) }
                if request.editsField && code == "input_failed" { return report(.uncertain) }
                report(.rejected)
            } catch ViewerError.stopped {
                report(.unavailable)
            } catch {
                screen.subscription.discardQueuedInput()
                self.control = nil
                if case ViewerError.uncertain = error { report(.uncertain) }
                else { report(.unavailable) }
            }
        }
    }

    func close(completion: @escaping () -> Void) {
        endpoint.life.stop()
        video.async {
            self.input.async {
                self.control = nil
                self.exports.async {
                    self.observations.async {
                        DispatchQueue.main.async { completion() }
                    }
                }
            }
        }
    }
}
