import AppKit
import Darwin

// Feed phased input through the same transform and bridge as the native view.
// A separate client observes the recognizers. No window or host input is used.
@main
struct LiveInput {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            let args = CommandLine.arguments
            guard args.count == 6, ["expand", "shrink", "rotate"].contains(args[2]),
                  let delta = Double(args[3]), let x = Double(args[4]), let y = Double(args[5])
            else { throw ViewerError.invalid }
            let life = Lifetime()
            let line = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
            let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]), grant: try Grant.parse(line), life: life)
            let connection = try Connection(endpoint)
            let geometry = try connection.geometry()
            var input = Trackpad()
            let kind: Trackpad.Kind = args[2] == "rotate" ? .rotate : .magnify
            let center = CGPoint(x: x, y: y)
            guard input.update(kind, phase: .began, delta: delta / 4, time: 0,
                               anchor: center, geometry: geometry) == nil,
                  input.update(kind, phase: .changed, delta: delta / 2, time: 0.1,
                               anchor: nil, geometry: geometry) == nil,
                  let action = input.update(kind, phase: .ended, delta: delta / 4, time: 0.3,
                                            anchor: nil, geometry: geometry),
                  action.name == "multi_touch", try connection.geometry() == action.geometry,
                  !input.active else { throw ViewerError.invalid }
            let result = try connection.send(action.name, args: action.args, before: now() + 1,
                                             current: { life.running })
            guard result == .dispatched else { throw ViewerError.uncertain }
        } catch {
            exit(2)
        }
    }
}
