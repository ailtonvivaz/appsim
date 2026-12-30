import AppKit
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

private func checkScreenshot() throws {
    // Odd width exercises the difference between PNG and H.264 dimensions.
    let buffer = NSMutableData()
    guard let raster = CGContext(data: nil, width: 3, height: 6, bitsPerComponent: 8, bytesPerRow: 12,
             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let image = raster.makeImage(),
          let encoder = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
    else { throw ViewerError.invalid }
    CGImageDestinationAddImage(encoder, image, nil)
    guard CGImageDestinationFinalize(encoder) else { throw ViewerError.invalid }
    let png = buffer as Data
    let surface = ["width": 1, "height": 2, "revision": 4]
    let geometry = try Geometry(["geometry": surface])
    func metadata(_ data: Data) -> JSON {
        ["geometry": surface, "length": data.count, "sequence": 5, "scale": 3,
         "sha256": SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()]
    }
    let info = metadata(png)
    let text = png.base64EncodedString()
    var chunks = ScreenshotChunks()
    try chunks.append(["index": 0, "chunk": String(text.prefix(11))])
    guard (try? chunks.finish(info, geometry: geometry, scale: 3)) == nil else { throw ViewerError.invalid }
    for bad in [["index": 0, "chunk": "a"] as JSON, ["index": 2, "chunk": "a"],
                ["index": true, "chunk": "a"], ["index": 1, "chunk": ""],
                ["index": 1, "chunk": String(repeating: "a", count: 65537)]] {
        guard (try? chunks.append(bad)) == nil else { throw ViewerError.invalid }
    }
    try chunks.append(["index": 1, "chunk": String(text.dropFirst(11))])
    let shot = try chunks.finish(info, geometry: geometry, scale: 3)
    guard shot.bytes == png, shot.pixels == CGSize(width: 3, height: 6) else { throw ViewerError.invalid }
    for change in [["length": png.count + 1] as JSON, ["scale": 2], ["sequence": false],
                   ["sha256": String(repeating: "0", count: 64)],
                   ["geometry": ["width": 1, "height": 2, "revision": 5]]] {
        let bad = info.merging(change) { _, new in new }
        guard (try? chunks.finish(bad, geometry: geometry, scale: 3)) == nil else { throw ViewerError.invalid }
    }
    var wrongSize = png
    wrongSize[19] = 4
    for invalid in [png.dropLast(), wrongSize] {
        var bad = ScreenshotChunks()
        try bad.append(["index": 0, "chunk": invalid.base64EncodedString()])
        guard (try? bad.finish(metadata(invalid), geometry: geometry, scale: 3)) == nil else { throw ViewerError.invalid }
    }
}

// A synthetic bi-planar buffer exercises the same read-only inspection as
// a decoded frame. No actual application content is needed for this test.
private func ink(luma: UInt8, markPlane: Int? = nil, width: Int = 804, height: Int = 1748,
                 scale: Int = 2) throws -> StatusInk? {
    var image: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              nil, &image) == kCVReturnSuccess, let image else { throw ViewerError.invalid }
    guard CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { throw ViewerError.invalid }
    do {
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { throw ViewerError.invalid }
            let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let length = pitch * CVPixelBufferGetHeightOfPlane(image, plane)
            memset(base, plane == 0 ? Int32(luma) : 128, length)
            if plane == markPlane {
                let y = 10 * scale / (plane + 1)
                base.storeBytes(of: UInt8(0), toByteOffset: pitch * y + 100 * scale, as: UInt8.self)
            }
        }
    }
    return StatusInk.inspect(image, scale: scale)
}

private func checkTrackpad(_ geometry: Geometry, changed: Geometry) throws {
    var pad = Trackpad()
    let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
    func begin(_ point: CGPoint?) throws {
        guard pad.update(.magnify, phase: .began, delta: 0, time: 0, anchor: point, geometry: geometry) == nil
        else { throw ViewerError.invalid }
    }
    func finish(_ display: Geometry) -> Action? {
        pad.update(.magnify, phase: .ended, delta: 1, time: 0.2, anchor: nil, geometry: display)
    }
    for point in [center, CGPoint(x: 2, y: center.y), CGPoint(x: center.x, y: 1)] {
        try begin(point)
        guard let action = finish(geometry), action.name == "multi_touch",
              action.args["revision"] as? UInt64 == geometry.revision, action.args["ms"] as? Int == 200,
              let paths = action.args["points"] as? [[String: CGFloat]], paths.count == 2,
              finish(geometry) == nil else { throw ViewerError.invalid }
        for axis in ["x", "y"] {
            let anchor = axis == "x" ? point.x : point.y
            let limit = axis == "x" ? geometry.size.width : geometry.size.height
            guard let a = paths[0][axis], let b = paths[1][axis],
                  let c = paths[0]["to_" + axis], let d = paths[1]["to_" + axis],
                  min(a, b, c, d) >= 0, max(a, b, c, d) < limit,
                  a + b == 2 * anchor, c + d == 2 * anchor, d - c == 2 * (b - a)
            else { throw ViewerError.invalid }
        }
    }
    for point: CGPoint? in [nil, .zero, CGPoint(x: -1, y: 4)] {
        try begin(point)
        guard finish(geometry) == nil else { throw ViewerError.invalid }
    }
    try begin(center)
    guard finish(changed) == nil, !pad.active else { throw ViewerError.invalid }
    try begin(center)
    guard pad.update(.magnify, phase: .cancelled, delta: 1, time: 0.1, anchor: nil, geometry: geometry) == nil,
          finish(geometry) == nil else { throw ViewerError.invalid }
    try begin(center)
    guard pad.update(.magnify, phase: .ended, delta: 0.001, time: 0.1, anchor: nil, geometry: geometry) == nil
    else { throw ViewerError.invalid }
    try begin(center)
    guard pad.update(.magnify, phase: .changed, delta: .nan, time: 0.1, anchor: nil, geometry: geometry) == nil,
          finish(geometry) == nil else { throw ViewerError.invalid }
}

private func checkRotation(_ portrait: Geometry, _ landscape: Geometry) throws {
    let legacy = ScreenOrientation.supported(by: [:])
    let both = ScreenOrientation.supported(by: ["orientations": ["landscape", "portrait"]])
    guard legacy == both, both == [.portrait, .landscape] else { throw ViewerError.invalid }
    for (screen, other, orientation, target) in [
        (portrait, landscape, ScreenOrientation.portrait, ScreenOrientation.landscape),
        (landscape, portrait, .landscape, .portrait)
    ] {
        let single = ScreenOrientation.supported(by: ["orientations": [orientation.rawValue]])
        let locked = ScreenRotation(on: screen, supported: single)
        let next = ScreenRotation(on: screen, supported: both)
        let turn = Action("rotate", ["orientation": target.rawValue], screen)
        guard locked == .fixed(orientation), !locked.enabled, !locked.permits(turn),
              locked.title.contains(orientation.rawValue.capitalized + " Only"),
              locked.help.contains(orientation.rawValue + " only"),
              locked.control(canDrive: false, commands: []) == locked,
              next == .turn(target), next.enabled, next.permits(turn),
              next.control(canDrive: true, commands: ["rotate"]) == next,
              next.control(canDrive: true, commands: []) == .unavailable,
              next.control(canDrive: false, commands: ["rotate"]) == .unavailable,
              !next.permits(Action("rotate", [:], screen)),
              !next.permits(Action("rotate", ["orientation": orientation.rawValue], screen)),
              ScreenRotation(on: other, supported: legacy) == .turn(orientation),
              ScreenRotation(on: other, supported: single) == .turn(orientation)
        else { throw ViewerError.invalid }

        var pad = Trackpad()
        let point = CGPoint(x: screen.size.width / 2, y: screen.size.height / 2)
        _ = pad.update(.rotate, phase: .began, delta: 0, time: 0, anchor: point, geometry: screen)
        guard let gesture = pad.update(.rotate, phase: .ended, delta: 40, time: 0.2, anchor: nil,
                                       geometry: screen),
              gesture.name == "multi_touch", locked.permits(gesture)
        else { throw ViewerError.invalid }

        for invalid: Any in [NSNull(), "portrait", [String](), ["unknown"], [true]] {
            let malformed = ScreenOrientation.supported(by: ["orientations": invalid])
            let unavailable = ScreenRotation(on: screen, supported: malformed)
            guard unavailable == .unavailable, !unavailable.enabled,
                  !unavailable.permits(turn), unavailable.permits(gesture) else { throw ViewerError.invalid }
        }
    }
}

// A read may finish after a user choice or a reconnect. No AppKit state,
// live engine, credential or captured app data is needed for these checks.
private func checkDevice(_ grant: Grant) throws {
    func verify(_ value: Bool) throws { if !value { throw ViewerError.invalid } }
    let commands: Set<String> = ["look", "lifecycle", "appearance", "text_size", "app_state"]
    let fields = ["width": 402, "height": 874, "revision": 13]
    let geometry = try Geometry(["geometry": fields])
    let life = Lifetime()
    try life.applyAccess([:])
    try verify(life.canDrive)
    try verify((try? life.applyAccess(["can_drive": 1])) == nil)
    try life.applyAccess(["can_drive": true])
    try verify(life.canDrive)
    try life.applyAccess(["can_drive": false])
    try life.applyAccess([:])
    try verify(!life.canDrive)
    let old = Subscription(), fresh = Subscription()
    let waiting = old.inputEpoch
    try verify(old.accepts(waiting))
    old.discardQueuedInput()
    try verify(old.active && !old.accepts(waiting) && old.accepts(old.inputEpoch))
    old.invalidate()
    try verify(!old.active && !old.accepts(old.inputEpoch) && fresh.active && old != fresh)

    var state = DeviceState()
    for setting in DeviceSetting.allCases {
        try verify(state.available(setting, commands: commands, canDrive: true))
        try verify(!state.available(setting, commands: commands, canDrive: false))
        try verify(!state.available(setting, commands: [setting.rawValue], canDrive: true))
        try verify(!state.available(setting, commands: [setting.reading.rawValue], canDrive: true))
        for choice in setting.choices {
            let action = choice.action(on: geometry)
            try verify(action.name == setting.rawValue && action.geometry == geometry)
            try verify(action.args.count == 1 && action.args["value"] as? String == choice.value)
        }
    }
    try verify(DeviceSetting.textSize.choices.count == 12)
    for choice in DeviceSetting.textSize.choices {
        let look: JSON = ["geometry": fields, "style": "dark", "text": "UICTContentSizeCategory" + choice.value]
        try verify(DeviceReading.look.parse(look, on: geometry) == [.appearance: "dark", .textSize: choice.value])
    }
    let unknown: JSON = ["geometry": fields, "style": "system", "text": "arbitrary"]
    try verify(DeviceReading.look.parse(unknown, on: geometry).isEmpty)
    var phase: JSON = ["geometry": fields, "state": "background", "hostApplicationState": "active",
                       "hostSceneState": "active", "simulated": true, "processSuspended": false]
    try verify(DeviceReading.lifecycle.parse(phase, on: geometry) == [.appState: "background"])
    for bad in [["simulated": 1] as JSON, ["processSuspended": true], ["state": "active"],
                ["geometry": ["width": 402, "height": 874, "revision": 12]]] {
        let value = phase.merging(bad) { _, new in new }
        try verify(DeviceReading.lifecycle.parse(value, on: geometry).isEmpty)
    }
    phase["state"] = "foreground"
    try verify(DeviceReading.lifecycle.parse(phase, on: geometry) == [.appState: "foreground"])

    state.refresh(commands: commands)
    guard let initial = state.next() else { throw ViewerError.invalid }
    state.refresh(commands: commands)
    try verify(state.next() == nil)
    guard let theme = state.begin(.appearance), let size = state.begin(.textSize) else { throw ViewerError.invalid }
    try verify(state.begin(.appearance) == nil)
    state.finish(.appearance, id: theme)
    state.accept([.appearance: "light", .textSize: "L", .appState: "foreground"], for: initial)
    try verify(state.observed == [.appState: "foreground"] && state.next() == nil)
    state.finish(.textSize, id: size)
    guard let updated = state.next() else { throw ViewerError.invalid }
    try verify(updated.readings == [.look])
    state.accept([.appearance: "dark", .textSize: "XL"], for: updated)
    try verify(state.observed == [.appearance: "dark", .textSize: "XL", .appState: "foreground"])
    state = DeviceState()
    state.refresh(commands: commands)
    guard let reconnected = state.next() else { throw ViewerError.invalid }
    state.accept([.appearance: "dark"], for: updated)
    try verify(state.observed.isEmpty)
    state.accept([.appState: "background"], for: reconnected)
    try verify(state.observed == [.appState: "background"])

    var attempts = 0, queries = 0
    func lostReply() throws -> JSON { attempts += 1; throw ViewerError.disconnected }
    func operation() -> JSON {
        queries += 1
        return ["instance": grant.instance, "generation": grant.generation, "state": "complete",
                "result": ["value": ["dispatched": true]]]
    }
    try verify(Connection.dispatch(grant: grant, issue: lostReply, recover: operation) == .recovered)
    try verify(attempts == 1 && queries == 1)
    do {
        _ = try Connection.dispatch(grant: grant, issue: lostReply, recover: {
            var different = operation()
            different["generation"] = "different"
            return different
        })
        throw ViewerError.invalid
    } catch ViewerError.uncertain {}
    try verify(attempts == 2 && queries == 2)
    do {
        _ = try Connection.dispatch(grant: grant, issue: {
            attempts += 1
            throw ViewerError.rejected("denied")
        }, recover: operation)
        throw ViewerError.invalid
    } catch ViewerError.rejected("denied") {}
    try verify(attempts == 3 && queries == 2)
}

private func checkEditing(_ surface: Geometry) throws {
    func check(_ condition: Bool) throws {
        if !condition { throw ViewerError.check("editing") }
    }
    let commands = ["key", "type"]
    let originals = ["select_all", "return", "delete_backward"]
    let names = originals + ["copy", "cut", "paste", "move_left", "move_right", "select_left", "select_right"]
    func negotiate(_ list: Any, commands offered: [String] = ["key", "type"]) throws -> Set<EditingKey> {
        try EditingKey.negotiated(["edit_keys": list, "fidelity": ["key": "focused_field"]], commands: offered)
    }
    let legacy = try EditingKey.negotiated([:], commands: commands)
    let current = try negotiate(names)
    let limited = try negotiate(originals + ["copy", "future_v2"])
    try check(legacy == [.selectAll, .enter, .backspace] && current == Set(EditingKey.allCases))
    try check(limited == legacy.union([.copy]))
    try check(try EditingKey.negotiated([:], commands: ["type"]).isEmpty)
    try check((try? negotiate(names, commands: ["type"])) == nil)
    try check((try? negotiate(names, commands: ["key", "key"])) == nil)
    try check((try? EditingKey.negotiated(["edit_keys": names], commands: commands)) == nil)
    let invalid: [Any] = [NSNull(), "key", [], ["copy"], ["select_all", "return", false],
                          names + ["copy"], names + ["future", "future"]]
    for list in invalid { try check((try? negotiate(list)) == nil) }
    for name in ["", "Copy", "paste\n", "9", "x_", "future__v2", "ç", String(repeating: "x", count: 33)] {
        try check((try? negotiate(originals + [name])) == nil)
    }

    let shortcuts: [(String, NSEvent.ModifierFlags, EditingKey)] = [
        ("a", .command, .selectAll), ("C", [.command, .capsLock], .copy),
        ("x", .command, .cut), ("v", .command, .paste),
        ("\u{f702}", [.function, .numericPad], .moveLeft), ("\u{f703}", [], .moveRight),
        ("\u{f702}", .shift, .selectLeft), ("\u{f703}", [.shift, .function, .numericPad], .selectRight)
    ]
    for (text, flags, key) in shortcuts {
        try check(EditingKey.shortcut(text, modifiers: flags, phoneFocused: true) == key)
        try check(EditingKey.shortcut(text, modifiers: flags, phoneFocused: false) == nil)
        try check(EditingKey.shortcut(text, modifiers: flags.union(.option), phoneFocused: true) == nil)
        try check(key.action(on: surface, commands: ["type"]) == nil)
    }
    try check(EditingKey.shortcut("v", modifiers: [], phoneFocused: true) == nil)
    try check(EditingKey.shortcut("x", modifiers: [.shift, .command], phoneFocused: true) == nil)
    try check(EditingKey.enter.action(on: surface, commands: ["type"])?.args["text"] as? String == "\n")
    try check(EditingKey.backspace.action(on: surface, commands: ["type"])?.args["text"] as? String == "\u{8}")
    for key in EditingKey.allCases {
        let old = key.action(on: surface, commands: Set(commands))
        try check((old != nil) == legacy.contains(key))
        guard let action = key.action(on: surface, commands: Set(commands), editKeys: current)
        else { throw ViewerError.check("editing") }
        try check(action.name == "key" && action.args["key"] as? String == key.rawValue)
        try check(action.args["revision"] as? UInt64 == surface.revision)
        try check(EditingKey.permits(action.args, in: current))
        // A new driver can drop previously advertised editing actions.
        try check(EditingKey.permits(action.args, in: limited) == limited.contains(key))
        try check(!EditingKey.permits(action.args.merging(["text": ""]) { _, new in new }, in: current))
    }
}

// Pure protocol and coordinate checks. Never instantiate NSApplication here.
func selfTest() throws {
    try checkPhoneShell()
    try checkStatusClock()
    try checkPointer()
    try checkDisplaySettings()
    try inspectionSelfTest()
    try checkInstanceTools()
    try recordingSelfTest()
    func check(_ condition: Bool) throws {
        if !condition { throw ViewerError.invalid }
    }
    let port = Pipe()
    let reader = Reader(port.fileHandleForReading.fileDescriptor, life: Lifetime())
    let packet = Data([0, 0, 0, 1, 0x65, 0x88])
    let header = Data([6, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 240, 63])
    let line = Data("hello".utf8)
    try port.fileHandleForWriting.write(contentsOf: line + Data([10]) + header + packet)
    try port.fileHandleForWriting.close()
    try check(reader.line(until: now() + 1) == line)
    let first = try reader.frame(first: true)
    try check(first.header.keyframe && first.bytes == packet)
    try check(AccessUnit(first.bytes).body == Data([0, 0, 0, 2, 0x65, 0x88]))
    try check((try? AccessUnit(Data([0, 0, 0, 1, 0, 0, 0, 1]))) == nil)
    try check((try? PacketHeader(Data(repeating: 0, count: 13), first: true)) == nil)
    try check((try? reader.frame(first: false)) == nil)
    var dependent = header
    dependent[4] = 0
    try check((try? PacketHeader(dependent, first: true)) == nil)
    try check((try? PacketHeader(dependent, first: false)) != nil)
    var oversized = header
    oversized[3] = 2
    try check((try? PacketHeader(oversized, first: false)) == nil)

    let request: JSON = ["v": 2, "id": "probe", "instance": "target", "generation": "start", "ticket": "intent"]
    var response = request
    response["ok"] = ["dispatched": true]
    try check(Bridge.validate(response, request)["dispatched"] as? Bool == true)
    for key in ["id", "v", "instance", "generation", "ticket"] {
        var changed = response
        changed[key] = "different"
        try check((try? Bridge.validate(changed, request)) == nil)
    }
    try check((try? Bridge.validate(["v": true, "id": "test", "ok": [:]],
                                    ["v": 1, "id": "test"])) == nil)
    var chunk = request
    chunk["chunk"] = "cG5n"
    try Bridge.validateBinding(chunk, request)
    try check((try? Bridge.validate(chunk, request)) == nil)
    chunk["ok"] = [:] as JSON
    try check((try? Bridge.validateBinding(chunk, request)) == nil)
    try check((try? Geometry(["geometry": ["width": true, "height": 874, "revision": 1]])) == nil)
    let fake: JSON = ["auth": String(repeating: "1", count: 64), "instance": String(repeating: "2", count: 32),
                      "generation": String(repeating: "3", count: 32)]
    try checkDevice(Grant.parse(JSONSerialization.data(withJSONObject: fake)))
    try check((try? Grant.parse(Data("{}".utf8))) == nil)
    for size in [CGSize(width: 402, height: 874), CGSize(width: 874, height: 402)] {
        let mapping = Projection(size, inside: CGRect(x: 24, y: 48, width: 480, height: 650))
        let center = mapping.point(CGPoint(x: mapping.rect.midX, y: mapping.rect.midY))
        try check(abs((center?.x ?? 0) - size.width / 2) < 0.001)
        try check(abs((center?.y ?? 0) - size.height / 2) < 0.001)
        try check(mapping.point(CGPoint(x: mapping.rect.minX, y: mapping.rect.minY)) == .zero)
        try check(mapping.point(.zero) == nil)
        try check(mapping.point(.zero, clamp: true) == .zero)
        let geometry = try Geometry(["geometry": ["width": Double(size.width), "height": Double(size.height),
                                                  "revision": UInt64(5)] as JSON])
        try check(geometry.pixels(scale: 2) == CGSize(width: size.width * 2, height: size.height * 2))
        try check(Action("touch", ["x": 40, "y": 100], geometry).args["revision"] as? UInt64 == 5)
        try check(geometry.selectScale(from: [1, 2, 3]) == 2)
    }
    let retina = try Geometry(["geometry": ["width": 393, "height": 852, "scale": 3, "revision": 1]])
    try check(retina.selectScale(from: [1, 2, 3]) == 3)
    try check(retina.selectScale(from: [1, 2, 3], maximum: 2) == 2)
    try check(retina.selectScale(from: [1, 3], maximum: 2) == 1)
    try check((try? retina.selectScale(from: [3], maximum: 2)) == nil)
    try check(retina.pixels(scale: 3) == CGSize(width: 1178, height: 2556))
    let insets: JSON = ["idiom": "phone", "safeArea": ["top": 62]]
    let portrait = try Geometry(["geometry": ["width": 402, "height": 874, "revision": 3, "visual": insets] as JSON])
    try checkEditing(portrait)
    let landscape = try Geometry(["geometry": ["width": 874, "height": 402, "revision": 4, "visual": insets] as JSON])
    for (value, expected) in [(true as Any, true), (false, false), (1, false), (NSNull(), false)] {
        var visual = insets
        visual["statusBarVisible"] = value
        let g = try Geometry(["geometry": ["width": 402, "height": 874, "revision": 3, "visual": visual] as JSON])
        try check(g.hasStatusArea == expected)
        try check((StatusInk.visible(.dark, on: g, framed: true, enabled: true) != nil) == expected)
    }
    for (style, expected) in [("light" as Any, StatusInk.light), ("dark", .dark),
                              ("automatic", .dark), ("unknown", .dark), (false, .dark), (NSNull(), .dark)] {
        var visual = insets
        visual["statusBarVisible"] = true
        visual["statusBarStyle"] = style
        let g = try Geometry(["geometry": ["width": 402, "height": 874, "revision": 3, "visual": visual] as JSON])
        try check(g.hasSameCoordinates(as: portrait))
        try check(StatusInk.visible(.dark, on: g, framed: true, enabled: true) == expected)
        try check(StatusInk.visible(nil, on: g, framed: true, enabled: true) == nil)
        try check(StatusInk.visible(.dark, on: g, framed: false, enabled: true) == nil)
        try check(StatusInk.visible(.light, on: g, framed: true, enabled: false) == nil)
        if style as? String == "dark" {
            try check(StatusInk.visible(.light, on: g, framed: true, enabled: true) == .dark)
        }
        visual["statusBarVisible"] = false
        let hidden = try Geometry(["geometry": ["width": 402, "height": 874, "revision": 3, "visual": visual] as JSON])
        try check(StatusInk.visible(.dark, on: hidden, framed: true, enabled: true) == nil)
    }
    try checkRotation(portrait, landscape)
    try checkTrackpad(portrait, changed: landscape)
    try checkTrackpad(landscape, changed: portrait)
    try check(StatusInk.visible(.dark, on: portrait, framed: true, enabled: true) == .dark)
    try check(StatusInk.visible(.light, on: portrait, framed: false, enabled: true) == nil)
    try check(StatusInk.visible(.light, on: portrait, framed: true, enabled: false) == nil)
    try check(StatusInk.visible(.dark, on: retina, framed: true, enabled: true) == nil)
    try check(StatusInk.visible(.dark, on: landscape, framed: true, enabled: true) == nil)
    try check(ink(luma: 225) == .dark)
    try check(ink(luma: 24) == .light)
    try check(ink(luma: 225, markPlane: 0) == nil)
    try check(ink(luma: 225, markPlane: 1) == nil)
    for (width, height) in [(374, 666), (834, 1194), (1194, 834)] {
        try check(ink(luma: 225, width: width, height: height, scale: 1) == .dark)
        for plane in 0...1 {
            try check(ink(luma: 225, markPlane: plane, width: width, height: height, scale: 1) == nil)
        }
    }
    try check(ink(luma: 225, width: 666, height: 374, scale: 1) == nil)
    try check(ink(luma: 225, width: 834, height: 1196, scale: 1) == nil)
    try checkScreenshot()
    print("Viewer framing, binding, video, projection, trackpad, rotation, device menu, simulated indicator and PNG checks passed")
}
