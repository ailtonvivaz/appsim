import Darwin
import Foundation

typealias JSON = [String: Any]

enum ViewerError: Error {
    case invalid, disconnected, stopped, video, uncertain
    case rejected(String)
    case check(String)
}

// Foundation bridges true to NSNumber(1) and vice versa. Keep flags,
// protocol versions and dimensions distinct when validating replies.
func number(_ value: Any?) -> NSNumber? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n
}

func boolean(_ value: Any?) -> Bool? {
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
}

func hexID(_ value: String, _ count: Int) -> Bool {
    value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

struct Grant: Decodable {
    let auth: String
    let instance: String
    let generation: String
    let build: String?

    static func parse(_ data: Data) throws -> Grant {
        let grant = try JSONDecoder().decode(Grant.self, from: data)
        guard hexID(grant.auth, 64), hexID(grant.instance, 32), hexID(grant.generation, 32),
              grant.build.map({ hexID($0, 64) }) ?? true else { throw ViewerError.invalid }
        return grant
    }
}

// The owner sends one grant on stdin. From then on, only parent death or
// explicit termination closes the viewer. Closing stdin is expected.
final class Lifetime {
    private let parent = getppid()
    private let lock = NSLock()
    private var stopped = false
    private var readOnly = false

    var running: Bool {
        lock.withLock { !stopped && getppid() == parent && parent > 1 }
    }

    func stop() { lock.withLock { stopped = true } }

    // Older engines omit can_drive. A denial applies to this grant across
    // reconnects, including a bridge opened by an older engine.
    var canDrive: Bool { lock.withLock { !readOnly && !stopped } }
    func denyInput() { lock.withLock { readOnly = true } }
    func applyAccess(_ hello: JSON) throws {
        guard let raw = hello["can_drive"] else { return }
        guard let allowed = boolean(raw) else { throw ViewerError.invalid }
        if !allowed { denyInput() }
    }

    func wait(_ fd: Int32, _ events: Int16, until deadline: TimeInterval) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while running {
            let remaining = deadline - now()
            guard remaining > 0 else { throw ViewerError.disconnected }
            let result = poll(&descriptor, 1, Int32(min(100, max(1, remaining * 1000))))
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw ViewerError.disconnected }
        }
        throw ViewerError.stopped
    }
}

func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

// Keep bytes following the stream header. A pipe read may contain both the
// JSON reply and the beginning of the first video frame.
final class Reader {
    let fd: Int32
    let life: Lifetime
    private var buffer = Data()
    private var chunk = [UInt8](repeating: 0, count: 65536)

    init(_ fd: Int32, life: Lifetime) {
        self.fd = fd
        self.life = life
    }

    private func fill(until end: TimeInterval) throws {
        while true {
            try life.wait(fd, Int16(POLLIN), until: end)
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk.prefix(n))
                return
            }
            if n == 0 || (errno != EINTR && errno != EAGAIN) { throw ViewerError.disconnected }
        }
    }

    func line(until end: TimeInterval, limit: Int = 65536, sensitive: Bool = false) throws -> Data {
        // The control bridge can stay open for the lifetime of the viewer.
        // Private reads have exactly one line and no following stream data.
        // Drop their scratch storage even on a malformed or partial reply.
        defer {
            if sensitive {
                chunk.withUnsafeMutableBytes { bytes in
                    if let base = bytes.baseAddress { _ = memset_s(base, bytes.count, 0, bytes.count) }
                }
                buffer.resetBytes(in: buffer.startIndex..<buffer.endIndex)
                buffer = Data()
            }
        }
        var scanned = 0
        while true {
            if let newline = buffer.dropFirst(scanned).firstIndex(of: 10) {
                let data = buffer[..<newline]
                guard !data.isEmpty && data.count < limit else { throw ViewerError.invalid }
                if sensitive {
                    guard buffer.index(after: newline) == buffer.endIndex else { throw ViewerError.invalid }
                    return data.withUnsafeBytes { Data($0) }
                }
                defer { buffer.removeSubrange(...newline) }
                return Data(data)
            }
            guard buffer.count < limit else { throw ViewerError.invalid }
            scanned = buffer.count
            try fill(until: end)
        }
    }

    func read(_ count: Int, until end: TimeInterval) throws -> Data {
        while buffer.count < count { try fill(until: end) }
        defer { buffer.removeFirst(count) }
        return Data(buffer.prefix(count))
    }

    func frame(first: Bool) throws -> Packet {
        // Idle screens may never send another frame. Once transmission
        // starts, a partial frame cannot keep renewing the read budget.
        if buffer.isEmpty { try fill(until: first ? now() + 8 : .infinity) }
        let end = now() + 3
        let header = try PacketHeader(read(13, until: end), first: first)
        return Packet(header: header, bytes: try read(header.count, until: end))
    }
}

struct Endpoint {
    let executable: URL
    let grant: Grant
    let life: Lifetime

    func manage(_ command: String, ticket: String? = nil) throws -> JSON {
        let bridge = try Bridge(self, live: false)
        return try bridge.request(command, ticket: ticket)
    }

    func reserve() throws -> String {
        guard let ticket = try manage("reserve")["ticket"] as? String,
              hexID(ticket, 32) else { throw ViewerError.invalid }
        return ticket
    }
}

// Each bridge owns one direct child. No engine paths or sockets are opened.
final class Bridge {
    let endpoint: Endpoint
    let live: Bool
    let reader: Reader
    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle

    init(_ endpoint: Endpoint, live: Bool = true) throws {
        guard endpoint.life.running else { throw ViewerError.stopped }
        self.endpoint = endpoint
        self.live = live
        let source = Pipe(), sink = Pipe()
        input = source.fileHandleForWriting
        output = sink.fileHandleForReading
        reader = Reader(output.fileDescriptor, life: endpoint.life)
        process.executableURL = endpoint.executable
        process.arguments = [live ? "control" : "request"]
        process.standardInput = source
        process.standardOutput = sink
        process.standardError = FileHandle.nullDevice
        for fd in [input.fileDescriptor, output.fileDescriptor] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw ViewerError.disconnected
            }
        }
        try process.run()
    }

    deinit {
        try? input.close()
        try? output.close()
        let end = now() + 0.7
        while process.isRunning && now() < end { usleep(5_000) }
        if process.isRunning { process.terminate() }
    }

    func request(_ command: String, args: JSON = [:], ticket: String? = nil,
                 onChunk: ((JSON) throws -> Void)? = nil) throws -> JSON {
        let grant = endpoint.grant
        let id = UUID().uuidString
        var envelope: JSON = ["v": live ? 2 : 1, "id": id, "cmd": command, "auth": grant.auth, "args": args]
        if live {
            envelope["instance"] = grant.instance
            envelope["generation"] = grant.generation
        }
        if let ticket { envelope["ticket"] = ticket }
        var data = try JSONSerialization.data(withJSONObject: envelope)
        data.append(10)
        guard data.count <= 65536 else { throw ViewerError.invalid }
        let end = now() + 7
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let fd = input.fileDescriptor
                try endpoint.life.wait(fd, Int16(POLLOUT), until: end)
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                if n > 0 { sent += n }
                else if n == 0 || (errno != EAGAIN && errno != EINTR) { throw ViewerError.disconnected }
            }
        }
        // A point inspection carries its complete tree. A shot line can
        // contain 64 KiB of base64 plus the envelope. Keep other replies
        // small. All chunks share the request's original deadline.
        let limit = command == "hit_test" ? 4 * 1024 * 1024 : (onChunk == nil ? 65536 : 65536 + 2048)
        let sensitive = command == "announcements" || command == "clipboard" || command == "hit_test"
        while true {
            var line = try reader.line(until: end, limit: limit, sensitive: sensitive)
            defer { if sensitive { line.resetBytes(in: line.startIndex..<line.endIndex) } }
            guard let reply = try JSONSerialization.jsonObject(with: line) as? JSON else { throw ViewerError.invalid }
            if let onChunk, command == "shot", reply["chunk"] != nil {
                try Self.validateBinding(reply, envelope)
                try onChunk(reply)
            } else {
                do {
                    return try Self.validate(reply, envelope)
                } catch ViewerError.rejected("denied") where live {
                    // Any verified live denial can invalidate a page visible
                    // elsewhere, even when video is idle.
                    endpoint.life.denyInput()
                    throw ViewerError.rejected("denied")
                }
            }
        }
    }

    static func validateBinding(_ reply: JSON, _ request: JSON) throws {
        guard let id = request["id"] as? String, reply["id"] as? String == id,
              let version = request["v"] as? Int, number(reply["v"]) as? Int == version,
              ["chunk", "ok", "error"].filter({ reply[$0] != nil }).count == 1
        else { throw ViewerError.invalid }
        for key in ["instance", "generation", "ticket"] {
            if let expected = request[key] as? String, reply[key] as? String != expected {
                throw ViewerError.invalid
            }
        }
    }

    static func validate(_ reply: JSON, _ request: JSON) throws -> JSON {
        try validateBinding(reply, request)
        if let code = reply["error"] as? String { throw ViewerError.rejected(code) }
        guard let ok = reply["ok"] as? JSON else { throw ViewerError.invalid }
        return ok
    }
}

struct Geometry: Equatable {
    let size: CGSize
    let revision: UInt64
    let preferredScale: Int
    let statusLayout: StatusLayout?
    var hasStatusArea: Bool { statusLayout != nil }
    let preferredStatusInk: StatusInk?
    let statusBarTime: String?
    private let sequence: UInt64?

    // Time is overlay content, available only on a dedicated geometry read.
    // Input, observations and exports must survive a minute change or a
    // response that intentionally omits the clock.
    static func == (lhs: Geometry, rhs: Geometry) -> Bool {
        lhs.hasSameCoordinates(as: rhs) && lhs.preferredScale == rhs.preferredScale &&
            lhs.statusLayout == rhs.statusLayout && lhs.preferredStatusInk == rhs.preferredStatusInk
    }

    // A decoded frame can wait for the renderer while a later status read
    // reaches the view. Order those replies by the engine's observation
    // sequence. The simulated time itself may legitimately move backwards.
    func isOlderObservation(than other: Geometry) -> Bool {
        guard size == other.size else { return false }
        if revision != other.revision { return revision < other.revision }
        guard let sequence, let otherSequence = other.sequence else { return false }
        return sequence < otherSequence
    }

    init(_ reply: JSON) throws {
        guard let value = reply["geometry"] as? JSON,
              let width = number(value["width"])?.doubleValue, (1...8192).contains(width),
              let height = number(value["height"])?.doubleValue, (1...8192).contains(height),
              let revision = number(value["revision"]) as? UInt64 else { throw ViewerError.invalid }
        size = CGSize(width: width, height: height)
        self.revision = revision
        sequence = number(reply["sequence"]) as? UInt64
        preferredScale = (number(value["scale"])?.doubleValue ?? 2) >= 3 ? 3 : 2
        let visual = value["visual"] as? JSON
        let insets = visual?["safeArea"] as? JSON
        let top = number(insets?["top"])?.doubleValue ?? 0
        // Older engines only reported host bar height. The explicit
        // flag lets the app hide the decoration without losing its top inset.
        // A missing, automatic or unknown preference uses the decoded contrast.
        preferredStatusInk = (visual?["statusBarStyle"] as? String).flatMap(StatusInk.init(rawValue:))
        let visible = visual?["statusBarVisible"]
        if (visible == nil || boolean(visible) == true), let layout = StatusLayout(size: size),
           visual?["idiom"] as? String == layout.idiom, (layout.height...100).contains(top) {
            statusLayout = layout
            statusBarTime = StatusArtwork.parseTime(visual?["statusBarTime"])
        } else {
            statusLayout = nil
            statusBarTime = nil
        }
    }

    func pixels(scale: Int) -> CGSize {
        CGSize(width: Int((size.width * CGFloat(scale)).rounded()) & ~1,
               height: Int((size.height * CGFloat(scale)).rounded()) & ~1)
    }

    func selectScale(from supported: Set<Int>, maximum: Int = 3) throws -> Int {
        for candidate in [3, 2, 1] where candidate <= min(preferredScale, maximum) && supported.contains(candidate) {
            let resolution = pixels(scale: candidate)
            if Picture.supported(resolution) { return candidate }
        }
        throw ViewerError.video
    }
}

struct Connection {
    let pipe: Bridge
    let build: String
    let commands: Set<String>
    let editKeys: Set<EditingKey>
    let orientations: Set<ScreenOrientation>
    let locationSupport: LocationFlag
    let simulatedClock: Bool
    let scales: Set<Int>
    private let captureScales: Set<Int>

    init(_ endpoint: Endpoint, expected: String? = nil) throws {
        pipe = try Bridge(endpoint)
        let hello = try pipe.request("hello")
        guard hello["engine"] as? String == "appsim", number(hello["protocol"]) as? Int == 2,
              hello["instance"] as? String == endpoint.grant.instance,
              hello["generation"] as? String == endpoint.grant.generation,
              let build = hello["build"] as? String, hexID(build, 64),
              expected == nil || build == expected,
              endpoint.grant.build == nil || build == endpoint.grant.build,
              let commands = hello["commands"] as? [String],
              Set(["geometry", "stream"]).isSubset(of: commands)
        else { throw ViewerError.invalid }
        editKeys = try EditingKey.negotiated(hello, commands: commands)
        try endpoint.life.applyAccess(hello)
        self.build = build
        var negotiated = Set(commands)
        if !InspectedSlider.supported(by: hello) { negotiated.remove("adjust") }
        if !InstanceToolRequest.supportsFill(hello) { negotiated.remove("fill") }
        if !InstanceToolRequest.supportsAnnouncements(hello) { negotiated.remove("announcements") }
        for group in PreferenceGroup.allCases where !group.supported(by: hello) {
            negotiated.remove(group.rawValue)
        }
        if boolean(hello["offline"]) != true || boolean(hello["synthetic_camera"]) != true ||
           !negotiated.contains("camera") {
            negotiated.remove("camera_source")
        }
        self.commands = negotiated
        simulatedClock = boolean(hello["simulated_clock"]) == true
        orientations = ScreenOrientation.supported(by: hello)
        locationSupport = LocationFlag(hello["supports_location_services"])
        scales = Set(hello["stream_scales"] as? [Int] ?? [1])
        captureScales = Set(hello["capture_scales"] as? [Int] ?? [1])
    }

    func supportsCapture(at scale: Int) -> Bool {
        commands.contains("shot") && captureScales.contains(scale)
    }

    func geometry() throws -> Geometry { try Geometry(pipe.request("geometry")) }

    func stream(_ geometry: Geometry, scale: Int) throws {
        var args: JSON = ["fps": 60]
        if scale != 1 { args["scale"] = scale }
        let header = try pipe.request("stream", args: args)
        let pixels = geometry.pixels(scale: scale)
        guard header["codec"] as? String == "h264", header["format"] as? String == "annexb",
              number(header["scale"]) as? Int == scale, number(header["fps"]) as? Int == 60,
              let points = header["points"] as? [Any], points.count == 2,
              number(points[0])?.doubleValue == geometry.size.width,
              number(points[1])?.doubleValue == geometry.size.height,
              let dimensions = header["pixels"] as? [Any], dimensions.count == 2,
              number(dimensions[0]) as? Int == Int(pixels.width),
              number(dimensions[1]) as? Int == Int(pixels.height)
        else { throw ViewerError.video }
    }

    enum Receipt { case dispatched, recovered }

    func send(_ command: String, args: JSON, before expiry: TimeInterval,
              current: () -> Bool) throws -> Receipt {
        guard commands.contains(command) else { throw ViewerError.rejected("unsupported") }
        // A replacement control pipe can advertise fewer keys than the
        // video connection. Check the exact edit before reserving a ticket.
        if command == "key", !EditingKey.permits(args, in: editKeys) {
            throw ViewerError.rejected("unsupported")
        }
        if command == "location", locationSupport == .invalid ||
            (args["enabled"] != nil && locationSupport != .on) {
            throw ViewerError.rejected("unsupported")
        }
        guard current() else { throw ViewerError.stopped }
        guard pipe.endpoint.life.canDrive else { throw ViewerError.rejected("denied") }
        let ticket = try pipe.endpoint.reserve()
        guard current() else { throw ViewerError.stopped }
        guard pipe.endpoint.life.canDrive else { throw ViewerError.rejected("denied") }
        guard now() < expiry else { throw ViewerError.rejected("input_expired") }
        return try Self.dispatch(grant: pipe.endpoint.grant, issue: {
            try pipe.request(command, args: args, ticket: ticket)
        }, recover: {
            try pipe.endpoint.manage("operation", ticket: ticket)
        })
    }

    static func dispatch(grant: Grant, issue: () throws -> JSON, recover: () throws -> JSON) throws -> Receipt {
        do {
            let receipt = try issue()
            guard boolean(receipt["dispatched"]) == true else { throw ViewerError.uncertain }
            return .dispatched
        } catch ViewerError.rejected(let code) where !["outcome_unknown", "deadline"].contains(code) {
            throw ViewerError.rejected(code)
        } catch {
            // Query the existing intent. Never issue another mutation after
            // losing a response. A dispatch receipt alone proves no UI effect.
            guard let result = try? recover(),
                  result["instance"] as? String == grant.instance,
                  result["generation"] as? String == grant.generation,
                  result["state"] as? String == "complete",
                  let receipt = result["result"] as? JSON, let value = receipt["value"] as? JSON,
                  boolean(value["dispatched"]) == true else { throw ViewerError.uncertain }
            return .recovered
        }
    }
}
