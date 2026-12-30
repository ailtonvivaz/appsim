// Standalone macOS client. Compile with swiftc -parse-as-library -O counter.swift -o counter
// Pass the absolute paths of the packaged CLI and one Counter.app. No SDK or registry access.
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

private typealias JSON = [String: Any]
private let imageLimit = 16 * 1024 * 1024

// Only fixed messages reach stderr. Never forward child output, paths or credentials.
private enum Failure: String, Error {
    case arguments = "expected absolute CLI and counter app paths"
    case transport = "bridge disconnected or timed out"
    case invalid = "invalid response"
    case rejected = "request rejected"
    case build = "unsupported or changed build"
    case lease = "responsive lease not observed"
    case unavailable = "counter unavailable"
    case image = "invalid capture"
    case marker = "counter and marker did not agree"
    case uncertain = "tap outcome unknown"
    case effect = "effect missing"
    case cleanup = "cleanup not confirmed"
}

private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

private func identifier(_ field: Any?, length: Int = 32) throws -> String {
    guard let s = field as? String, s.utf8.count == length,
          s.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw Failure.invalid }
    return s
}

private func number(_ value: Any?) -> NSNumber? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n
}

private func integer(_ value: Any?) -> Int? { number(value).flatMap { Int($0.stringValue) } }

private func flag(_ value: Any?) -> Bool? {
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
}

private struct Target {
    let instance: String
    let generation: String
    let build: String

    init(_ value: JSON, build: String) throws {
        instance = try identifier(value["instance"])
        generation = try identifier(value["generation"])
        self.build = build
    }

    func matches(_ value: JSON) -> Bool {
        value["instance"] as? String == instance && value["generation"] as? String == generation
    }
}

// Management uses a fresh process per request. Live calls share a single
// ordered control pipe, including all the chunks of each screenshot.
private final class Bridge {
    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private let auth: String
    private let target: Target?
    private let version: Int
    private var buffer = Data()
    private var block = [UInt8](repeating: 0, count: 65536)

    init(_ client: Client, _ target: Target?, control: Bool = false) throws {
        auth = client.auth
        self.target = target
        version = control ? 2 : 1
        let source = Pipe(), sink = Pipe()
        input = source.fileHandleForWriting
        output = sink.fileHandleForReading
        for fd in [input.fileDescriptor, output.fileDescriptor] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw Failure.transport }
        }
        process.executableURL = client.cli
        process.arguments = [control ? "control" : "request"]
        process.standardInput = source
        process.standardOutput = sink
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func waitForExit() -> Bool {
        let end = now() + 1
        while process.isRunning && now() < end { usleep(2_000) }
        return !process.isRunning
    }

    func finish() throws {
        try input.close()
        guard waitForExit(), process.terminationStatus == 0 else { throw Failure.transport }
    }

    deinit {
        try? input.close()
        try? output.close()
        if !waitForExit() { process.terminate() }
    }

    private func wait(_ fd: Int32, _ events: Int16, until end: TimeInterval) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while now() < end {
            let ms = Int32(max(1, ceil((end - now()) * 1000)))
            let result = poll(&descriptor, 1, ms)
            if result > 0 { return }
            if result == 0 || errno != EINTR { break }
        }
        throw Failure.transport
    }

    private func line(until end: TimeInterval) throws -> JSON {
        let limit = 4 * 1024 * 1024 + 1024
        var scanned = 0
        while true {
            if let newline = buffer.dropFirst(scanned).firstIndex(of: 10) {
                let line = buffer[..<newline]
                guard line.count < limit, let reply = try JSONSerialization.jsonObject(with: line) as? JSON
                else { throw Failure.invalid }
                buffer.removeSubrange(...newline)
                return reply
            }
            scanned = buffer.count
            guard scanned < limit else { throw Failure.invalid }
            try wait(output.fileDescriptor, Int16(POLLIN), until: end)
            let n = Darwin.read(output.fileDescriptor, &block, block.count)
            if n > 0 { buffer.append(contentsOf: block.prefix(n)) }
            else if n == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.transport }
        }
    }

    func call(_ command: String, args: JSON = [:], ticket: String? = nil) throws -> JSON {
        let id = UUID().uuidString
        var request: JSON = ["v": version, "id": id, "cmd": command, "auth": auth, "args": args]
        request["instance"] = target?.instance
        request["generation"] = target?.generation
        request["ticket"] = ticket
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(10)
        guard data.count <= 65536 else { throw Failure.invalid }
        let end = now() + (["inspect", "launch", "dispose"].contains(command) ? 120 : 10)
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                try wait(input.fileDescriptor, Int16(POLLOUT), until: end)
                let n = Darwin.write(input.fileDescriptor, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                if n > 0 { sent += n }
                else if n == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.transport }
            }
        }
        var encoded = Data(), index = 0
        while true {
            let reply = try line(until: end)
            guard integer(reply["v"]) == version, reply["id"] as? String == id,
                  target?.matches(reply) != false, ticket == nil || reply["ticket"] as? String == ticket,
                  ["ok", "error", "chunk"].filter({ reply[$0] != nil }).count == 1 else { throw Failure.invalid }
            if reply["error"] != nil { throw Failure.rejected }
            if let chunk = reply["chunk"] as? String {
                guard command == "shot", integer(reply["index"]) == index, index < 342,
                      (1...65536).contains(chunk.utf8.count),
                      encoded.count + chunk.utf8.count <= (imageLimit + 2) / 3 * 4 else { throw Failure.image }
                encoded.append(contentsOf: chunk.utf8)
                index += 1
                continue
            }
            guard var result = reply["ok"] as? JSON else { throw Failure.invalid }
            if command == "shot" {
                guard let png = Data(base64Encoded: encoded), (33...imageLimit).contains(png.count),
                      integer(result["length"]) == png.count,
                      result["sha256"] as? String == hex(SHA256.hash(data: png)) else { throw Failure.image }
                result["png"] = png
            }
            return result
        }
    }
}

private struct Client {
    let cli: URL
    let auth: String

    func manage(_ command: String, _ target: Target? = nil, args: JSON = [:], ticket: String? = nil) throws -> JSON {
        let bridge = try Bridge(self, target)
        let value = try bridge.call(command, args: args, ticket: ticket)
        try bridge.finish()
        return value
    }

    func reserve() throws -> String { try identifier(manage("reserve")["ticket"]) }

    func inspect(_ path: String) throws -> String {
        let info = try manage("inspect", args: ["path": path])
        guard info["platform"] as? String == "ios-simulator", info["architecture"] as? String == "arm64"
        else { throw Failure.build }
        return try identifier(info["build"], length: 64)
    }

    func status(_ run: Target, command: String = "status") throws -> JSON {
        let state = try manage(command, run)
        guard run.matches(state), state["build"] as? String == run.build else { throw Failure.invalid }
        return state
    }

    func renew(_ run: Target) throws {
        let renewal = try manage("renew", run, ticket: reserve())
        guard integer(renewal["expires_ms"]) != nil else { throw Failure.lease }
    }

    func ready(_ run: Target) throws {
        var state = try status(run)
        guard let original = integer(state["expires_ms"]) else { throw Failure.lease }
        let startDeadline = now() + 120
        var next = now() + 10
        while state["health"] as? String != "interactive" {
            guard now() < startDeadline, state["stage"] as? String != "exited" else { throw Failure.unavailable }
            if now() >= next {
                try renew(run)
                next = now() + 10
            }
            usleep(50_000)
            state = try status(run)
        }
        try renew(run)
        guard ProcessInfo.processInfo.environment["APPSIM_VERIFY_LEASE"] == "1" else { return }
        let deadline = now() + 40
        next = now() + 8
        while now() < deadline {
            state = try status(run)
            guard state["stage"] as? String != "exited" else { throw Failure.lease }
            if state["health"] as? String == "interactive", let expiry = integer(state["expires_ms"]),
               let probe = integer(state["last_probe_ms"]), expiry > original, probe > original {
                print("Observed a responsive UI past the original lease")
                return
            }
            if now() >= next {
                try renew(run)
                next = now() + 8
            }
            usleep(250_000)
        }
        throw Failure.lease
    }

    func close(_ run: Target) throws {
        let stop = try manage("stop", run)
        guard flag(stop["accepted"]) == true || stop["stage"] as? String == "exited" else { throw Failure.cleanup }
        let deadline = now() + 10
        while true {
            let state = try status(run)
            if state["stage"] as? String == "exited", state["cleanup"] as? String == "complete" {
                guard state["storage"] as? String == "retained", integer(state["confirmed_ms"]) != nil
                else { throw Failure.cleanup }
                // The terminal record may precede release of the lifetime
                // lock. Wait for reconciliation before issuing a single ticket.
                let current = try status(run, command: "reconcile")
                if current["held"] == nil || flag(current["held"]) == false { break }
            }
            guard now() < deadline else { throw Failure.cleanup }
            usleep(50_000)
        }
        let grant = try manage("grant", run, args: ["role": "dispose"])
        let disposer = Client(cli: cli, auth: try identifier(grant["auth"], length: 64))
        let ticket = try disposer.reserve()
        // Reconciliation can finish an admitted disposal after a lost reply.
        let receipt = try? disposer.manage("dispose", run, ticket: ticket)
        for _ in 0..<2 {
            let state = try status(run, command: "reconcile")
            guard state["stage"] as? String == "exited", state["cleanup"] as? String == "complete",
                  state["storage"] as? String == "disposed", flag(state["held"]) != true
            else { throw Failure.cleanup }
        }
        if receipt == nil {
            let operation = try disposer.manage("operation", ticket: ticket)
            guard run.matches(operation), operation["state"] as? String == "complete" else { throw Failure.cleanup }
        }
    }
}

private struct Geometry: Equatable {
    let width: Double
    let height: Double
    let revision: Int

    init(_ reply: JSON) throws {
        guard let geometry = reply["geometry"] as? JSON, let revision = integer(geometry["revision"]), revision >= 0,
              let width = number(geometry["width"])?.doubleValue, width > 0, width <= 65536,
              let height = number(geometry["height"])?.doubleValue, height > 0, height <= 65536
        else { throw Failure.invalid }
        self.width = width
        self.height = height
        self.revision = revision
    }
}

private struct Tree {
    let geometry: Geometry
    let nodes: [String: JSON]

    init?(_ reply: JSON) throws {
        geometry = try Geometry(reply)
        guard let all = reply["nodes"] as? [JSON], let partial = flag(reply["partial"]) else { throw Failure.invalid }
        if partial { return nil }
        var selected: [String: JSON] = [:]
        for node in all {
            guard let name = node["id"] as? String, ["count", "marker", "increment"].contains(name) else { continue }
            guard selected[name] == nil else { throw Failure.unavailable }
            selected[name] = node
        }
        guard selected.count == 3 else { return nil }
        nodes = selected
    }

    var count: String? { nodes["count"]?["label"] as? String }

    func center(_ id: String) throws -> CGPoint {
        guard let node = nodes[id], let frame = node["frame"] as? [Any], frame.count == 4 else { throw Failure.invalid }
        for key in ["covered", "disabled", "offscreen"] where node[key] != nil {
            guard flag(node[key]) == false else { throw Failure.unavailable }
        }
        let f = frame.compactMap { number($0)?.doubleValue }
        guard f.count == 4, f[2] > 0, f[3] > 0 else { throw Failure.invalid }
        let x = f[0] + f[2] / 2, y = f[1] + f[3] / 2
        guard x >= 0, x < geometry.width, y >= 0, y < geometry.height else { throw Failure.unavailable }
        return CGPoint(x: x, y: y)
    }
}

// Decode only a bounded 8-bit RGB or RGBA PNG. Cropping in image coordinates
// keeps the top-left origin of the tree independent of the drawing context.
private func markerMatches(_ shot: JSON, _ tree: Tree, initial: Bool) throws -> Bool {
    guard try Geometry(shot) == tree.geometry else { return false }
    let point = try tree.center("marker")
    let width = Int(tree.geometry.width.rounded()), height = Int(tree.geometry.height.rounded())
    guard shot["scale"] == nil || integer(shot["scale"]) == 1,
          let png = shot["png"] as? Data, png.count >= 33,
          png.starts(with: [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]),
          png[24] == 8, png[25] == 2 || png[25] == 6,
          width * height <= 16 * 1024 * 1024,
          png[16..<20].reduce(0, { $0 * 256 + Int($1) }) == width,
          png[20..<24].reduce(0, { $0 * 256 + Int($1) }) == height,
          let source = CGImageSourceCreateWithData(png as CFData, nil), CGImageSourceGetCount(source) == 1,
          CGImageSourceGetStatus(source) == .statusComplete,
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == width, image.height == height,
          let patch = image.cropping(to: CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)),
          let rgb = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: rgb, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                      CGImageAlphaInfo.premultipliedLast.rawValue),
          let pixel = context.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.image }
    context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let r = Int(pixel[0]), g = Int(pixel[1]), b = Int(pixel[2])
    return initial ? r > max(g, b) + 40 : g > max(r, b) + 40
}

private func observe(_ control: Bridge, initial: Bool) throws -> Tree {
    let deadline = now() + (initial ? 8 : 3)
    let expected = initial ? "0" : "1"
    var observed: Tree?
    while now() < deadline {
        if let tree = try Tree(control.call("tree")) {
            if tree.count == expected {
                observed = tree
                break
            }
            if initial || tree.count != "0" { throw Failure.marker }
        }
        usleep(50_000)
    }
    guard var tree = observed else {
        // In the inert fixture, require direct evidence that both the count
        // and the rendered marker stayed unchanged after dispatch.
        guard !initial, let zero = try Tree(control.call("tree")), zero.count == "0" else { throw Failure.unavailable }
        guard try markerMatches(control.call("shot"), zero, initial: true),
              let fresh = try Tree(control.call("tree")), fresh.geometry == zero.geometry, fresh.count == "0"
        else { throw Failure.marker }
        throw Failure.effect
    }
    // The compositor may lag behind the counter. Only repeat observations.
    let end = now() + 3
    while true {
        let matches = try markerMatches(control.call("shot"), tree, initial: initial)
        guard let fresh = try Tree(control.call("tree")), fresh.count == expected else { throw Failure.marker }
        if matches, fresh.geometry == tree.geometry, try fresh.center("marker") == tree.center("marker") {
            return fresh
        }
        guard now() < end else { throw Failure.marker }
        usleep(50_000)
        tree = fresh
    }
}

private func interact(_ owner: Client, _ run: Target) throws {
    try owner.ready(run)
    let control = try Bridge(owner, run, control: true)
    let hello = try control.call("hello")
    guard run.matches(hello), hello["engine"] as? String == "appsim", integer(hello["protocol"]) == 2,
          let version = hello["version"] as? String, !version.isEmpty, hello["fidelity"] is JSON,
          flag(hello["offline"]) == true,
          hello["build"] as? String == run.build, hello["can_drive"] == nil || flag(hello["can_drive"]) == true,
          let commands = hello["commands"] as? [String], Set(["tree", "touch", "shot"]).isSubset(of: commands)
    else { throw Failure.build }
    let before = try observe(control, initial: true)
    let point = try before.center("increment")
    let ticket = try owner.reserve()
    let args: JSON = ["x": point.x, "y": point.y, "revision": before.geometry.revision]
    do {
        let receipt = try control.call("touch", args: args, ticket: ticket)
        guard flag(receipt["dispatched"]) == true, integer(receipt["sequence"]) != nil else { throw Failure.uncertain }
    } catch {
        // Query only the original ticket after a lost acknowledgement.
        _ = try? owner.manage("operation", ticket: ticket)
        throw Failure.uncertain
    }
    _ = try observe(control, initial: false)
    try control.finish()
}

@main
private enum Counter {
    static func check() throws {
        let args = CommandLine.arguments
        guard args.count == 3, args[1].hasPrefix("/"), args[2].hasPrefix("/") else { throw Failure.arguments }
        let auth = SymmetricKey(size: .bits256).withUnsafeBytes { hex($0) }
        let owner = Client(cli: URL(fileURLWithPath: args[1]), auth: auth)
        let app = args[2], build = try owner.inspect(app)
        let ticket = try owner.reserve()
        let launch: JSON = ["path": app, "build": build, "name": "counter-\(UUID())", "offline": true]
        let run: Target
        do {
            run = try Target(owner.manage("launch", args: launch, ticket: ticket), build: build)
        } catch {
            // A launch can be admitted even if the bridge loses the reply.
            if let record = try? owner.manage("operation", ticket: ticket),
               let admitted = try? Target(record, build: build) { try owner.close(admitted) }
            throw error
        }
        let result = Result { try interact(owner, run) }
        try owner.close(run)
        guard try owner.inspect(app) == build else { throw Failure.build }
        try result.get()
        print("0 to 1, green PNG marker, stopped and disposed")
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        do { try check() }
        catch {
            let reason = (error as? Failure)?.rawValue ?? Failure.transport.rawValue
            fputs("Error: \"\(reason)\"\n", stderr)
            exit(1)
        }
    }
}
