import Foundation

// Pure protocol checks. No window, connection, system clipboard or URL handler.
func checkInstanceTools() throws {
    try checkInstanceConsole()
    try checkPrivateLines()
    try checkAnnouncements()
    try checkFocusedText()
    typealias Request = InstanceToolRequest
    let commands: Set<String> = ["clipboard", "set_clipboard", "open", "traffic"]
    guard InstanceTool.visible(commands, canDrive: true) == [.clipboard, .link, .network],
          InstanceTool.visible(commands, canDrive: false) == [.network],
          InstanceTool.visible(["open", "clipboard"], canDrive: false).isEmpty,
          InstanceTool.visible(["set_clipboard"], canDrive: true) == [.clipboard],
          InstanceTool.visible(["clipboard"], canDrive: true) == [.clipboard],
          InstanceTool.visible([], canDrive: true).isEmpty,
          Request.clipboard.name == "clipboard", Request.clipboard.args.isEmpty,
          Request.clipboard.requiresDriver, !Request.clipboard.mutates,
          !Request.clipboard.allowed(commands, canDrive: false),
          !Request.clipboard.allowed(["set_clipboard"], canDrive: true),
          Request.traffic.name == "traffic", Request.traffic.args.isEmpty,
          !Request.traffic.requiresDriver, !Request.traffic.mutates,
          Request.traffic.allowed(commands, canDrive: false)
    else { throw ViewerError.check("instance tool access") }

    let full = String(repeating: "🌐", count: 2048)
    guard let write = Request.setClipboard(full), write.name == "set_clipboard",
          write.args.count == 1, write.args["text"] as? String == full,
          write.mutates, write.requiresDriver, !write.allowed(commands, canDrive: false),
          Request.clear.name == write.name, Request.clear.args["text"] as? String == "",
          Request.clear.mutates, Request.clear.requiresDriver, Request.setClipboard("") == nil,
          case .clipboard(let revealed)? = InstanceToolReport(.clipboard, ["text": full]),
          revealed == full, case .clipboard("")? = InstanceToolReport(.clipboard, ["text": ""]),
          InstanceToolReport(.clipboard, ["text": false]) == nil
    else { throw ViewerError.check("instance clipboard") }
    for invalid in [full + "x", "a\0b"] {
        guard Request.setClipboard(invalid) == nil,
              InstanceToolReport(.clipboard, ["text": invalid]) == nil
        else { throw ViewerError.check("clipboard limits") }
    }

    let link = "fixture://demo/" + String(repeating: "x", count: 2033)
    guard link.utf8.count == 2048, let open = Request.open(link), open.name == "open",
          open.args.count == 1, open.args["url"] as? String == link,
          open.mutates, open.requiresDriver, !open.allowed(commands, canDrive: false),
          Request.open("fixture+demo://item/1?q=a%20b#section") != nil
    else { throw ViewerError.check("instance link") }
    for invalid in ["", link + "x", "/relative", "fixture://a b", "fixture:a\n", "fixture:a\0",
                    "fixture://name:password@demo/", "fixture://a@demo", "fixture://demo/%zz",
                    "file:///example", "HTTPS://example.invalid", "app-settings:", "tel:0", "data:,"] {
        guard Request.open(invalid) == nil else { throw ViewerError.check("link validation") }
    }

    let totals: JSON = ["available": true, "partial": true, "started": 4, "completed": 3,
                        "in_flight": 1, "failed": 1, "http_responses": 2, "http_errors": 1,
                        "bytes_sent": 10, "bytes_received": UInt64.max, "duration_ms": 42,
                        "extra": "ignored"]
    guard case .network(let rows)? = InstanceToolReport(.network, totals),
          rows.map({ $0.1 }) == [4, 1, 3, 1, 2, 1, 10, UInt64.max, 42],
          case .unavailable? = InstanceToolReport(.network, ["partial": true, "available": false])
    else { throw ViewerError.check("network totals") }
    for change: JSON in [["partial": 1], ["partial": false], ["available": 1], ["started": 2],
                         ["in_flight": 0], ["completed": 0], ["failed": 4], ["http_responses": 4],
                         ["http_errors": 3], ["bytes_received": -1], ["duration_ms": 1.5],
                         ["bytes_sent": true], ["failed": "1"]] {
        let invalid = totals.merging(change) { _, new in new }
        guard InstanceToolReport(.network, invalid) == nil else { throw ViewerError.check("network validation") }
    }

    let camera: Set<String> = ["camera", "camera_source"]
    let qr = String(repeating: "é", count: 128)
    guard InstanceTool.visible(["camera"], canDrive: true).isEmpty,
          InstanceTool.visible(["camera_source"], canDrive: true).isEmpty,
          InstanceTool.visible(camera, canDrive: true) == [.camera],
          InstanceTool.visible(camera, canDrive: false) == [.camera],
          Request.camera.allowed(camera, canDrive: false), Request.camera.name == "camera",
          Request.camera.args.isEmpty, !Request.camera.mutates, !Request.camera.requiresDriver,
          let graphic = Request.source(1, qr: ""), graphic.name == "camera_source",
          graphic.args.count == 1, graphic.args["source"] as? Int == 1, graphic.args["qr"] == nil,
          let overlay = Request.source(2, qr: qr), overlay.args["qr"] as? String == qr,
          overlay.args["source"] as? Int == 2, overlay.mutates, overlay.requiresDriver,
          overlay.allowed(camera, canDrive: true), !overlay.allowed(camera, canDrive: false),
          !overlay.allowed(["camera_source"], canDrive: true), !overlay.allowed(["camera"], canDrive: true),
          Request.source(0, qr: "") == nil, Request.source(3, qr: "") == nil,
          Request.source(2, qr: qr + "x") == nil, Request.source(1, qr: "a\0b") == nil
    else { throw ViewerError.check("synthetic camera controls") }

    let state: JSON = ["available": true, "running": true, "interrupted": false, "position": "front",
                       "authorized": true, "frames": 12, "photos": 2, "scans": 3,
                       "source": 2, "qr_enabled": true, "qr": qr]
    guard case .camera(2, let summary)? = InstanceToolReport(.camera, state),
          !summary.contains(qr), summary.contains("Red"), summary.contains("Front"),
          summary.contains("QR on"), summary.contains("Running"), summary.contains("Allowed")
    else { throw ViewerError.check("synthetic camera status") }
    for change: JSON in [["available": false], ["source": 0], ["source": 3], ["source": true],
                         ["position": "external"], ["qr_enabled": 1], ["authorized": 0], ["running": 1],
                         ["photos": 0.5], ["scans": -1], ["interrupted": 1], ["frames": "0"]] {
        let invalid = state.merging(change) { _, new in new }
        guard InstanceToolReport(.camera, invalid) == nil else { throw ViewerError.check("camera validation") }
    }

    var gate = InstanceToolGate()
    guard let old = gate.start(), gate.busy, gate.start() == nil else { throw ViewerError.check("tool in flight") }
    gate.cancel()
    guard !gate.busy, let next = gate.start(), !gate.finish(old), gate.busy,
          gate.finish(next), !gate.busy, !gate.finish(next)
    else { throw ViewerError.check("late tool response") }
}

private func checkPrivateLines() throws {
    let port = Pipe()
    let reader = Reader(port.fileHandleForReading.fileDescriptor, life: Lifetime())
    let input = port.fileHandleForWriting
    let text = Data("🌐".utf8)
    try input.write(contentsOf: text + Data([10]))
    guard try reader.line(until: now() + 1, sensitive: true) == text
    else { throw ViewerError.check("private read") }
    try input.write(contentsOf: text + Data([10]))
    guard (try? reader.line(until: now() + 1, limit: 2, sensitive: true)) == nil
    else { throw ViewerError.check("oversize private read") }
    let following = Data("next".utf8)
    try input.write(contentsOf: following + Data([10]))
    try input.close()
    guard try reader.line(until: now() + 1) == following
    else { throw ViewerError.check("discarded private read") }
}

private func checkAnnouncements() throws {
    typealias Request = InstanceToolRequest
    let hello: JSON = ["commands": ["announcements"], "can_drive": true,
                       "capture_announcements": true, "fidelity": ["announcements": "partial"]]
    guard Request.supportsAnnouncements(hello),
          InstanceTool.visible(["announcements"], canDrive: true) == [.announcements],
          InstanceTool.visible(["announcements"], canDrive: false).isEmpty,
          let first = InstanceTool.announcements.read, first.name == "announcements",
          first.requiresDriver, !first.mutates, first.args.count == 1, first.args["limit"] as? Int == 16,
          first.allowed(["announcements"], canDrive: true), !first.allowed(["announcements"], canDrive: false),
          !first.allowed(["console"], canDrive: true), Request.announcements(limit: 0) == nil,
          Request.announcements(limit: 17) == nil
    else { throw ViewerError.check("announcement access") }
    for key in hello.keys {
        var missing = hello
        missing.removeValue(forKey: key)
        guard !Request.supportsAnnouncements(missing) else { throw ViewerError.check("partial announcement grant") }
    }
    for change: JSON in [["commands": ["console"]], ["can_drive": false], ["can_drive": 1],
                         ["capture_announcements": 1], ["capture_announcements": false],
                         ["fidelity": ["announcements": "full"]], ["fidelity": ["console": "partial"]]] {
        guard !Request.supportsAnnouncements(hello.merging(change) { _, new in new })
        else { throw ViewerError.check("invalid announcement grant") }
    }
    let start = ContinuousClock.now
    guard let reveal = ToolDisclosure(.announcements, from: start),
          reveal.visible(authorized: true, at: start + .seconds(14)),
          !reveal.visible(authorized: false, at: start),
          !reveal.visible(authorized: true, at: start + .seconds(15)),
          ToolDisclosure(.clipboard, from: start)?.visible(authorized: true, at: start + .seconds(19)) == true,
          ToolDisclosure(.console) == nil
    else { throw ViewerError.check("private tool expiry") }

    func entry(_ id: UInt64, _ change: JSON = [:]) -> JSON {
        let fields: JSON = ["id": id, "elapsed_ms": id, "truncated": false, "text": "post", "extra": "ignored"]
        return fields.merging(change) { _, new in new }
    }
    func page(_ entries: [JSON], _ change: JSON = [:]) -> JSON {
        let fields: JSON = ["sequence": 1, "partial": true, "oldest": entries.isEmpty ? 0 : 1,
                            "next": entries.last?["id"] ?? 0, "more": false, "entries": entries,
                            "expired": 0, "overwritten": 0, "diagnostic": "ignored"]
        return fields.merging(change) { _, new in new }
    }
    let full = String(repeating: "🌐", count: 128)
    var entries = (1...16).map { entry(UInt64($0)) }
    entries[0] = entry(1, ["text": full])
    let batch = page(entries, ["more": true])
    guard case .announcements(let snapshot)? = InstanceToolReport(.announcements, batch),
          snapshot.lines.count == 16, snapshot.lines[0].contains(full),
          snapshot.lines[15].hasPrefix("Post 16 "), snapshot.lines.allSatisfy({ !$0.contains("ignored") }),
          !String(reflecting: snapshot).contains(full), !String(describing: snapshot).contains(full),
          let after = snapshot.newer, after == 16, snapshot.evicted == 0,
          let next = Request.announcements(after: after, limit: 1),
          next.args.count == 2, next.args["after"] as? UInt64 == after, next.args["limit"] as? Int == 1,
          !next.mutates, !next.allowed(["announcements"], canDrive: false)
    else { throw ViewerError.check("announcement first page") }

    let natural = "\u{FEFF}e\u{301} 👩🏽‍💻 مرحبا"
    let raw = natural + "\n\r\t\\n\u{85}\u{2028}\u{2029}\u{202E}\u{2069}"
    let escaped = natural + "\\n\\r\\t\\\\n\\u{85}\\u{2028}\\u{2029}\\u{202E}\\u{2069}"
    let expected = "Post 17 · +17 ms · Truncated\n\u{2068}\(escaped)\u{2069}"
    let later = page([entry(17, ["truncated": true, "text": raw])], ["more": true])
    let trimmed = page([entry(21)], ["oldest": 21, "expired": 9, "overwritten": 11])
    guard case .announcements(let second)? = InstanceToolReport(.announcements, later, after: after, limit: 1),
          second.newer == 17, second.lines[0].utf8.elementsEqual(expected.utf8),
          InstanceToolReport(.announcements, later, after: after) == nil,
          case .announcements(let last)? = InstanceToolReport(.announcements, trimmed, after: after),
          last.evicted == 20, last.newer == nil,
          case .announcements(let empty)? = InstanceToolReport(.announcements, page([], ["next": 16]), after: after),
          empty.lines.isEmpty, empty.newer == nil,
          InstanceToolReport(.announcements, page([]), after: after) == nil
    else { throw ViewerError.check("announcement cursor and Unicode") }

    for change: JSON in [["sequence": 0], ["partial": 1], ["oldest": 0], ["oldest": 2], ["more": 1],
                         ["expired": UInt64.max, "overwritten": 1], ["next": 15],
                         ["entries": entries + [entry(17)], "next": 17]] {
        guard InstanceToolReport(.announcements, batch.merging(change) { _, new in new }) == nil
        else { throw ViewerError.check("announcement page bounds") }
    }
    for change: JSON in [["text": ""], ["text": full + "x"], ["text": false], ["text": "a\0b"],
                         ["id": 1], ["id": 3], ["elapsed_ms": 0], ["elapsed_ms": 60_001], ["truncated": 1]] {
        guard InstanceToolReport(.announcements, page([entry(1), entry(2, change)])) == nil
        else { throw ViewerError.check("announcement entry validation") }
    }
    guard InstanceToolReport(.announcements, page([entry(64)]), after: 63) != nil,
          InstanceToolReport(.announcements, page([entry(65)]), after: 64) == nil,
          InstanceToolReport(.announcements, page([entry(64)], ["more": true]), after: 63, limit: 1) == nil,
          InstanceToolReport(.announcements, page([]), limit: 0) == nil,
          InstanceToolReport(.announcements, page([]), limit: 17) == nil
    else { throw ViewerError.check("announcement retention") }
}

private func checkFocusedText() throws {
    typealias Request = InstanceToolRequest
    let grant: JSON = ["commands": ["fill"], "can_drive": true]
    guard Request.supportsFill(grant),
          !Request.supportsFill(["commands": ["fill"]]),
          !Request.supportsFill(["commands": ["fill"], "can_drive": 1]),
          !Request.supportsFill(["commands": ["fill"], "can_drive": false]),
          !Request.supportsFill(["commands": ["type", "key"], "can_drive": true]),
          InstanceTool.visible(["fill"], canDrive: true) == [.text],
          InstanceTool.visible(["fill"], canDrive: false).isEmpty,
          InstanceTool.visible(["type", "key"], canDrive: true).isEmpty,
          InstanceTool.text.read == nil, InstanceTool.text.limit == 512,
          InstanceToolReport(.text, ["text": "ignored"]) == nil,
          Request.replaceText("") == nil
    else { throw ViewerError.check("focused text access") }

    func surface(_ revision: UInt64, width: Int = 390) throws -> Geometry {
        try Geometry(["geometry": ["width": width, "height": 844, "revision": revision] as JSON])
    }
    let displayed = try surface(73), later = try surface(74), resized = try surface(73, width: 400)
    let full = String(repeating: "é", count: 256)
    for text in ["", full, "  e\u{301}\n👩🏽‍💻  ", "\n", " "] {
        let intent = text.isEmpty ? Request.clearField : Request.replaceText(text)
        guard let intent, intent.name == "fill", intent.requiresDriver, intent.mutates, intent.editsField,
              intent.allowed(["fill"], canDrive: true), !intent.allowed(["fill"], canDrive: false),
              !intent.allowed(["type", "key", "set_clipboard"], canDrive: true),
              let args = intent.mutationArgs(on: displayed, current: displayed), args.count == 2,
              args["revision"] as? UInt64 == displayed.revision,
              let wireText = args["text"] as? String, wireText.utf8.elementsEqual(text.utf8),
              intent.mutationArgs(on: displayed, current: later) == nil,
              intent.mutationArgs(on: displayed, current: resized) == nil
        else { throw ViewerError.check("focused text dispatch") }
    }
    guard Request.replaceText(full + "x") == nil, Request.replaceText("a\r\nb") == nil,
          Request.clear.mutationArgs(on: displayed, current: displayed)?["revision"] == nil
    else { throw ViewerError.check("focused text byte limit and scope") }
    for range in [0...9, 11...31, 127...159, 0x2028...0x2029] {
        for code in range {
            guard let scalar = Unicode.Scalar(code), Request.replaceText("a\(scalar)b") == nil
            else { throw ViewerError.check("focused text control character") }
        }
    }
}

private func checkInstanceConsole() throws {
    let first = InstanceToolRequest.console()
    guard InstanceTool.visible(["console"], canDrive: false).isEmpty,
          InstanceTool.visible(["console"], canDrive: true) == [.console],
          first.name == "console", first.args.isEmpty, first.requiresDriver, !first.mutates,
          first.allowed(["console"], canDrive: true), !first.allowed([], canDrive: true),
          !first.allowed(["console"], canDrive: false)
    else { throw ViewerError.check("console access") }

    func entry(_ id: UInt64, _ change: JSON = [:]) -> JSON {
        let base: JSON = ["id": id, "elapsed_ms": id, "source": "stdout", "level": "info",
                          "event": "ready", "inferred": false, "truncated": false, "message": "private text"]
        return base.merging(change) { _, new in new }
    }
    func page(_ rows: [JSON], next: UInt64, more: Bool = false) -> JSON {
        ["sequence": 1, "partial": true, "level": "info", "oldest": rows.isEmpty ? 0 : 1,
         "overwritten": 0, "expired": 0, "next": next, "more": more, "entries": rows,
         "diagnostic": "private text"]
    }
    let rows = (1...64).map { entry(UInt64($0)) }
    let full = page(rows, next: 64, more: true)
    guard case .console(let snapshot)? = InstanceToolReport(.console, full),
          snapshot.lines.count == 64, snapshot.minimum == "info",
          snapshot.lines.first?.hasSuffix("+64 ms") == true,
          snapshot.lines.last?.hasSuffix("+1 ms") == true,
          let cursor = snapshot.newer, cursor == 64
    else { throw ViewerError.check("console first page") }

    let request = InstanceToolRequest.console(after: cursor)
    let later = page([entry(65, ["event": "private code"]),
                      entry(66, ["source": "stderr", "level": "error", "event": "redacted",
                                 "inferred": true, "truncated": true])], next: 66)
    guard request.name == "console", request.args.count == 1, request.args["after"] as? UInt64 == cursor,
          request.requiresDriver, !request.mutates, !request.allowed(["console"], canDrive: false),
          InstanceToolReport(.console, later) == nil,
          case .console(let second)? = InstanceToolReport(.console, later, after: cursor),
          second.newer == nil, second.lines.count == 2,
          second.lines[0].contains("ERROR"), second.lines[0].contains("stderr"),
          second.lines[0].contains("inferred"), second.lines[0].contains("truncated"),
          second.lines.allSatisfy({ $0.contains("hidden") && !$0.contains("private") }),
          case .console(let empty)? = InstanceToolReport(.console, page([], next: 66), after: 66),
          empty.lines.isEmpty, empty.newer == nil
    else { throw ViewerError.check("console cursor and redaction") }

    var evicted = page([entry(6)], next: 6)
    evicted["oldest"] = 6
    evicted["overwritten"] = 3
    evicted["expired"] = 2
    guard case .console(let trimmed)? = InstanceToolReport(.console, evicted),
          trimmed.evicted == 5, trimmed.lines[0].contains("ready")
    else { throw ViewerError.check("console evictions") }
    for change: JSON in [["sequence": 0], ["partial": 1], ["oldest": 2], ["level": "unknown"],
                         ["level": "warning"], ["next": 2], ["expired": UInt64.max, "overwritten": 1],
                         ["entries": rows + [entry(65)], "next": 65], ["entries": [entry(1)], "next": 1]] {
        let invalid = full.merging(change) { _, new in new }
        guard InstanceToolReport(.console, invalid) == nil else { throw ViewerError.check("console bounds") }
    }
    for change: JSON in [["id": 3], ["source": "unknown"], ["level": "unknown"], ["level": "debug"],
                         ["inferred": true], ["truncated": true], ["event": 0], ["elapsed_ms": 0],
                         ["elapsed_ms": 60_001], ["inferred": true, "source": "stderr", "event": "redacted"]] {
        let invalid = page([entry(1), entry(2, change)], next: 2)
        guard InstanceToolReport(.console, invalid) == nil else { throw ViewerError.check("console entry") }
    }
}
