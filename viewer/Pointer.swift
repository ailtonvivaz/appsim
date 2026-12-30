import Foundation

// One contact spans a physical mouse press. Keep only the newest drag
// sample while a move is outstanding. Begin and end never wait for a tick.
struct Pointer {
    static let interval = 1.0 / 30
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let geometry: Geometry
    let epoch: UInt64
    let start: CGPoint
    let time: TimeInterval
    let count: Int
    let focus: EditStep

    private(set) var point: CGPoint
    private(set) var dragged = false
    private var submitted: CGPoint
    private var lastActivity: TimeInterval
    private var nextMove = -TimeInterval.infinity
    private var awaitingMove = false

    init(_ point: CGPoint, on geometry: Geometry, epoch: UInt64, time: TimeInterval,
         count: Int, after: UUID?) {
        self.geometry = geometry
        self.epoch = epoch
        self.start = point
        self.point = point
        self.submitted = point
        self.time = time
        self.lastActivity = time
        self.count = count
        self.focus = EditStep(after: after)
    }

    private func action(_ phase: String, at location: CGPoint) -> Action {
        var args: JSON = ["phase": phase, "pointer_id": id, "revision": geometry.revision,
                          "x": location.x, "y": location.y]
        if phase == "begin" { args["tap_count"] = count }
        return Action("pointer", args, geometry)
    }

    var begin: Action { action("begin", at: start) }
    var end: Action { action("end", at: point) }
    var cancel: Action { action("cancel", at: point) }

    mutating func update(_ location: CGPoint) {
        point = location
        if hypot(location.x - start.x, location.y - start.y) > 6 { dragged = true }
    }

    // The engine cancels an idle contact after five seconds and any
    // contact after a minute. Renew a stationary hold at three seconds.
    // A move at the same point renews the lease without a UIKit motion.
    func expired(at now: TimeInterval) -> Bool {
        now - time >= 60 || now - lastActivity >= 5
    }

    mutating func move(at now: TimeInterval) -> Action? {
        guard !awaitingMove, now >= nextMove, !expired(at: now),
              point != submitted || now - lastActivity >= 3 else { return nil }
        submitted = point
        lastActivity = now
        nextMove = now + Self.interval
        awaitingMove = true
        return action("move", at: submitted)
    }

    mutating func acknowledgeMove() {
        awaitingMove = false
    }
}
