import AppKit

// An AppKit gesture supplies relative changes. Accumulate them locally and
// submit a single simultaneous pair only after a matching end event.
struct Trackpad {
    enum Kind { case magnify, rotate }

    private struct Motion {
        let kind: Kind
        let geometry: Geometry
        let anchor: CGPoint
        let start: TimeInterval
        var amount: CGFloat = 0

        func action(at time: TimeInterval) -> Action? {
            let size = geometry.size
            let horizontal = min(anchor.x, size.width - 0.5 - anchor.x)
            let vertical = min(anchor.y, size.height - 0.5 - anchor.y)
            guard horizontal >= 0, vertical >= 0 else { return nil }

            // Keep the midpoint fixed, even near an edge. A straight path
            // past a quarter turn would approximate a pinch or cross fingers.
            let scale = kind == .magnify ? min(4, max(0.25, 1 + amount)) : 1
            let angle = kind == .rotate ? min(90, max(-90, -amount)) * .pi / 360 : 0
            let alongY = horizontal < 32 && vertical > horizontal
            let space = alongY ? vertical : horizontal
            let cross = alongY ? horizontal : vertical
            let inset = abs(sin(angle))
            let radius = min(56, space / max(1, scale), inset == 0 ? 56 : cross / inset)
            let dx = radius * cos(angle), dy = radius * sin(angle)
            // The app's Y axis points down. Rotate both endpoints together
            // when a horizontal pair would fall outside the screen.
            let start = alongY ? CGPoint(x: dy, y: dx) : CGPoint(x: dx, y: -dy)
            let end = alongY ? CGPoint(x: -dy, y: dx * scale) : CGPoint(x: dx * scale, y: dy)
            guard min(radius, radius * scale) >= 8, hypot(end.x - start.x, end.y - start.y) >= 8
            else { return nil }
            let paths = [CGFloat(-1), CGFloat(1)].map { sign in
                ["x": anchor.x + sign * start.x, "y": anchor.y + sign * start.y,
                 "to_x": anchor.x + sign * end.x, "to_y": anchor.y + sign * end.y]
            }
            let duration = Int(min(700, max(100, (time - self.start) * 1000)))
            return Action("multi_touch", ["points": paths, "ms": duration], geometry)
        }
    }

    private var motion: Motion?
    var active: Bool { motion != nil }

    mutating func cancel() { motion = nil }

    mutating func update(_ kind: Kind, phase: NSEvent.Phase, delta: CGFloat, time: TimeInterval,
                         anchor: CGPoint?, geometry: Geometry) -> Action? {
        if phase.contains(.cancelled) || !time.isFinite || !delta.isFinite {
            cancel()
            return nil
        }
        if phase.contains(.began) {
            cancel()
            guard let anchor, anchor.x.isFinite, anchor.y.isFinite else { return nil }
            motion = Motion(kind: kind, geometry: geometry, anchor: anchor, start: time)
        }
        guard var current = motion, current.geometry == geometry, current.kind == kind,
              time >= current.start, (current.amount + delta).isFinite else {
            cancel()
            return nil
        }
        current.amount += delta
        guard phase.contains(.ended) else {
            motion = current
            return nil
        }
        cancel()
        return current.action(at: time)
    }
}
