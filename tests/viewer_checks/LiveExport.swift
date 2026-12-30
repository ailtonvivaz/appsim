import Darwin
import Foundation

// Exercise the exact save path used after a panel selection. A real stream
// stays open while the viewer captures over independent control connections.
@main
struct LiveExport {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            guard CommandLine.arguments.count == 2 else { throw ViewerError.invalid }
            let life = Lifetime()
            let line = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
            let endpoint = Endpoint(executable: URL(fileURLWithPath: CommandLine.arguments[1]),
                                    grant: try Grant.parse(line), life: life)
            let stream = try Connection(endpoint, expected: nil)
            let geometry = try stream.geometry()
            let scale = try geometry.selectScale(from: stream.scales)
            let display = DisplayedScreen(stream, geometry, scale)
            try stream.stream(geometry, scale: scale)
            let packet = try stream.pipe.reader.frame(first: true)
            let frame = try VideoDecoder().convert(packet, scale: scale)
            guard frame.pixels == geometry.pixels(scale: scale), scale == 3 else {
                throw ViewerError.video
            }
            let session = Session(endpoint)
            let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("fixture.png")
            let sentinel = Data("previous file".utf8)
            try sentinel.write(to: url, options: .withoutOverwriting)
            session.save(display, to: url, current: { false }) { message in
                guard message == "Screen changed. Try again.",
                      (try? Data(contentsOf: url)) == sentinel else { exit(3) }
                session.save(display, to: url, current: { true }) { result in
                    guard result == "Screenshot saved" else { exit(4) }
                    withExtendedLifetime(stream) { session.close { exit(0) } }
                }
            }
            dispatchMain()
        } catch {
            // Keep credentials, destination paths and screenshot data private.
            exit(2)
        }
    }
}
