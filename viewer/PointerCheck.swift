import Foundation

func checkPointer() throws {
    let geometry = try Geometry(["geometry": ["width": 402, "height": 874, "revision": 9]])
    let origin = CGPoint(x: 14.5, y: 72)
    var contact = Pointer(origin, on: geometry, epoch: 4, time: 10, count: 1, after: nil)
    let id = contact.id

    func matches(_ action: Action?, _ phase: String, _ point: CGPoint, count: Int? = nil) -> Bool {
        guard let action, action.name == "pointer", action.geometry == geometry,
              action.args["pointer_id"] as? String == id,
              action.args["revision"] as? UInt64 == geometry.revision,
              action.args["phase"] as? String == phase,
              action.args["x"] as? CGFloat == point.x, action.args["y"] as? CGFloat == point.y,
              action.args.count == (count == nil ? 5 : 6) else { return false }
        return action.args["tap_count"] as? Int == count
    }

    guard hexID(id, 32), matches(contact.begin, "begin", origin, count: 1),
          contact.move(at: 10) == nil, contact.focus.after == nil else { throw ViewerError.invalid }
    let first = CGPoint(x: 32, y: 95)
    contact.update(first)
    guard matches(contact.move(at: 10.001), "move", first), contact.dragged else { throw ViewerError.invalid }
    contact.update(CGPoint(x: 61, y: 120))
    guard contact.move(at: 10.01) == nil else { throw ViewerError.invalid }
    contact.acknowledgeMove()
    guard contact.move(at: 10.03) == nil else { throw ViewerError.invalid }
    let last = CGPoint(x: 142.25, y: 200)
    contact.update(last)
    guard matches(contact.move(at: 10.04), "move", last) else { throw ViewerError.invalid }
    contact.update(origin)
    // The terminal position is available while the prior move is pending.
    guard contact.move(at: 10.5) == nil, matches(contact.end, "end", origin),
          matches(contact.cancel, "cancel", origin), contact.dragged else { throw ViewerError.invalid }

    var hold = Pointer(origin, on: geometry, epoch: 4, time: 20, count: 2, after: contact.focus.id)
    guard hold.id != id, hold.focus.after == contact.focus.id,
          hold.begin.args["tap_count"] as? Int == 2, hold.move(at: 22.99) == nil,
          hold.move(at: 23)?.args["phase"] as? String == "move",
          hold.expired(at: 28), hold.move(at: 28) == nil else { throw ViewerError.invalid }
    var stationary = Pointer(origin, on: geometry, epoch: 4, time: 40, count: 1, after: nil)
    for tick in stride(from: 43, to: 100, by: 3) {
        guard stationary.move(at: TimeInterval(tick)) != nil else { throw ViewerError.invalid }
        stationary.acknowledgeMove()
    }
    guard stationary.expired(at: 100), stationary.move(at: 100) == nil else { throw ViewerError.invalid }
}
