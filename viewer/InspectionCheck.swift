import Foundation

func inspectionSelfTest() throws {
    try checkInspectedSlider()
    let surface: JSON = ["width": 200, "height": 400, "revision": 7]
    let geometry = try Geometry(["geometry": surface])
    let point = CGPoint(x: 10, y: 20)
    let frame = CGRect(x: -10, y: 20, width: 30, height: 44)
    let exact: JSON = ["kind": "exact", "index": 1]
    let leaf: JSON = ["frame": [-10, 20, 30, 44], "role": "textField", "covered": true,
                      "secure": true, "id": "ignored", "label": "ignored", "value": "ignored"]
    let other: JSON = ["frame": [0, 0, 30, 44], "role": "button"]
    func read(_ hit: JSON = exact, change: JSON = [:], node: JSON = [:],
              at position: CGPoint = CGPoint(x: 10, y: 20)) -> Inspection {
        var reply: JSON = ["sequence": 1, "geometry": surface, "hit": hit,
                           "partial": false, "revision": String(repeating: "a", count: 64),
                           "nodes": [other, leaf.merging(node) { _, new in new }]]
        reply.merge(change) { _, new in new }
        return Inspection.parse(reply, at: position, on: geometry).inspection
    }

    let grouped = read(["kind": "grouped", "index": 1])
    guard read() == .match(role: .textField, grouped: false, frame: frame),
          read().title == "Text field",
          grouped == .match(role: .textField, grouped: true, frame: frame),
          grouped.title == "Text field · grouped",
          read(["kind": "exact", "index": 0]).title == "Button",
          read(node: ["role": "unrecognized"]).title == "Element",
          read(["kind": "ambiguous"]) == .ambiguous,
          read(["kind": "none"]) == .none,
          read(["kind": "partial"], change: ["partial": true]) == .partial,
          read(change: ["geometry": ["width": 200, "height": 400, "revision": 8]]) == .stale,
          read(change: ["geometry": ["width": 400, "height": 200, "revision": 7]]) == .stale,
          read(at: CGPoint(x: -1, y: 20)) == .stale,
          read(at: CGPoint(x: 20, y: 20)) == .unavailable,
          read(at: CGPoint(x: 10, y: 64)) == .unavailable else { throw ViewerError.invalid }

    for marker: JSON in [
        ["kind": "grouped"], ["kind": "none", "index": 0], ["kind": "unknown"],
        ["kind": "exact", "index": 1, "id": "ignored"], ["kind": "exact", "index": 2],
        ["kind": "exact", "index": true], ["kind": "exact", "index": 1.0],
        ["kind": "exact", "index": -1], ["kind": "partial"]
    ] {
        guard read(marker) == .unavailable else { throw ViewerError.invalid }
    }
    for change: JSON in [
        ["partial": true], ["partial": 0], ["revision": "bad"], ["sequence": 0],
        ["nodes": []], ["unchanged": true], ["web": true]
    ] {
        guard read(change: change) == .unavailable else { throw ViewerError.invalid }
    }
    for node: JSON in [
        ["role": "container"], ["web": true], ["secure": 1], ["offscreen": true],
        ["frame": [0, 0, 10]], ["frame": [0, 0, 20, -1]], ["frame": [0, 0, 0, 30]],
        ["frame": [0, 0, 20, false] as [Any]], ["frame": [0, 0, Double.infinity, 30]]
    ] {
        guard read(node: node) == .unavailable else { throw ViewerError.invalid }
    }

    // Clip to the app before mapping through letterboxing and a resize.
    let wide = Projection(geometry.size, inside: CGRect(x: 7, y: 9, width: 600, height: 600))
    let tall = Projection(geometry.size, inside: CGRect(x: 0, y: 0, width: 100, height: 400))
    guard wide.point(CGPoint(x: 172, y: 39)) == point, wide.point(CGPoint(x: 20, y: 39)) == nil,
          grouped.projected(in: wide) == CGRect(x: 157, y: 39, width: 30, height: 66),
          grouped.projected(in: tall) == CGRect(x: 0, y: 110, width: 10, height: 22),
          Inspection.partial.projected(in: tall) == nil, Inspection.ambiguous.projected(in: tall) == nil
    else { throw ViewerError.invalid }
}

private func checkInspectedSlider() throws {
    let commands: Set<String> = ["tree", "hit_test", "adjust"]
    let hello: JSON = ["commands": Array(commands), "can_drive": true, "fidelity": ["adjust": "simulated"]]
    guard InspectedSlider.supported(by: hello),
          !InspectedSlider.supported(by: hello.filter { $0.key != "can_drive" })
    else { throw ViewerError.check("slider access") }
    for change: JSON in [
        ["commands": ["adjust", "hit_test"]], ["commands": ["tree", "adjust"]],
        ["commands": ["tree", "hit_test"]], ["fidelity": [:]], ["fidelity": ["adjust": "native"]],
        ["can_drive": false], ["can_drive": 1]
    ] {
        guard !InspectedSlider.supported(by: hello.merging(change) { _, new in new })
        else { throw ViewerError.check("slider negotiation") }
    }

    let token = String(repeating: "b", count: 64)
    let point = CGPoint(x: 12.75, y: 31.25)
    let surface = ["width": 200, "height": 400, "revision": 7]
    let geometry = try Geometry(["geometry": surface])
    let changed = ["width": 200, "height": 400, "revision": 8]
    let next = try Geometry(["geometry": changed])
    let slider: JSON = ["role": "slider", "frame": [10, 20, 90, 44], "adjustment": token,
                        "label": "ignored", "id": "ignored", "value": "ignored"]
    let hit: JSON = ["kind": "exact", "index": 0]
    func read(_ node: JSON = [:], reply: JSON = [:], extra: [JSON] = [], drive: Bool = true) -> InspectionResult {
        let base: JSON = ["sequence": 1, "geometry": surface, "hit": hit, "partial": false,
                          "revision": String(repeating: "a", count: 64),
                          "nodes": [slider.merging(node) { _, new in new }] + extra]
        return Inspection.parse(base.merging(reply) { _, new in new }, at: point, on: geometry, canAdjust: drive)
    }

    let observed = read()
    guard let target = observed.slider, target.query.count == 3, target.point == point,
          read(drive: false).inspection == observed.inspection, read(drive: false).slider == nil,
          read(reply: ["sequence": 2]).slider == target,
          let grouped = read(reply: ["hit": ["kind": "grouped", "index": 0] as JSON]).slider,
          grouped != target, read(["frame": [11, 20, 90, 44]]).slider != target,
          read(["adjustment": String(repeating: "c", count: 64)]).slider != target,
          read(extra: [slider]).slider == nil, read(reply: ["geometry": changed]).slider == nil,
          !String(reflecting: observed).contains(token), !String(describing: observed).contains("ignored")
    else { throw ViewerError.check("slider binding") }
    for change: JSON in [
        ["adjustment": NSNull()], ["adjustment": token.uppercased()], ["adjustment": token + "1"],
        ["adjustment": String(token.dropLast())], ["role": "button"], ["webView": 0],
        ["transitioning": false], ["frame": [14, 20, 90, 44]]
    ] {
        guard read(change).slider == nil else { throw ViewerError.check("invalid slider node") }
    }
    for flag in ["secure", "disabled", "covered", "offscreen", "web", "scrolling"] {
        guard read([flag: false]).slider == target, read([flag: true]).slider == nil,
              read([flag: 0]).slider == nil, read([flag: NSNull()]).slider == nil
        else { throw ViewerError.check("unsafe slider state") }
    }
    for change: JSON in [
        ["scrolling": true], ["scrolling": 0], ["transitioning": true], ["transitioning": 0],
        ["hit": ["kind": "ambiguous"]], ["partial": true, "hit": ["kind": "partial"]]
    ] {
        guard read(reply: change).slider == nil else { throw ViewerError.check("unstable slider observation") }
    }
    let start = ContinuousClock.now
    let selection = SliderSelection(target, epoch: 2, from: start)
    guard selection.valid(on: geometry, epoch: 2, commands: commands, canDrive: true, at: start),
          !selection.valid(on: next, epoch: 2, commands: commands, canDrive: true, at: start),
          !selection.valid(on: geometry, epoch: 3, commands: commands, canDrive: true, at: start),
          !selection.valid(on: geometry, epoch: 2, commands: commands, canDrive: false, at: start),
          !selection.valid(on: geometry, epoch: 2, commands: ["hit_test"], canDrive: true, at: start),
          !selection.valid(on: geometry, epoch: 2, commands: commands, canDrive: true, at: start + .seconds(8))
    else { throw ViewerError.check("expired slider selection") }
    for direction in InspectedSlider.Direction.allCases {
        let action = Action(adjusting: target, direction: direction)
        guard action.name == "adjust", action.slider == target, action.geometry == geometry,
              action.args.count == 5, action.args["target"] as? String == token,
              action.args["revision"] as? UInt64 == geometry.revision,
              action.args["direction"] as? String == direction.rawValue,
              number(action.args["x"])?.doubleValue == point.x, number(action.args["y"])?.doubleValue == point.y,
              !String(reflecting: action).contains(token), !String(describing: action).contains(token),
              Action("adjust", action.args, geometry).slider == nil
        else { throw ViewerError.check("slider action") }
    }
}
