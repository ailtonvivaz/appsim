import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct Failure: Error {
    let message: String
}

private func require(_ condition: Bool, _ message: String, line: Int = #line) throws {
    guard condition else { throw Failure(message: "Line \(line) — \(message)") }
}

private func expect(_ error: ScreenshotError, line: Int = #line, _ action: () throws -> Void) throws {
    do { try action() }
    catch let caught as ScreenshotError where caught == error { return }
    throw Failure(message: "Line \(line) — unexpected success, expected \(error)")
}

// Exercise the production decoder with an odd-width, synthetic PNG. Keep
// the original bytes as the comparison target, independent of the writer.
private func fixture() throws -> (Screenshot, Data) {
    let data = NSMutableData()
    guard let canvas = CGContext(data: nil, width: 3, height: 6, bitsPerComponent: 8, bytesPerRow: 12,
              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { throw Failure(message: "Could not create the PNG fixture") }
    canvas.setFillColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: 3, height: 6))
    guard let image = canvas.makeImage() else { throw Failure(message: "Could not create the test raster") }
    CGImageDestinationAddImage(encoder, image, nil)
    guard CGImageDestinationFinalize(encoder) else { throw Failure(message: "Could not encode the PNG") }
    let bytes = data as Data
    let metadata: JSON = [
        "geometry": ["width": 1, "height": 2, "revision": 7],
        "scale": 3, "sequence": 11, "length": bytes.count,
        "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    ]
    var chunks = ScreenshotChunks()
    try chunks.append(["index": 0, "chunk": bytes.base64EncodedString()])
    return (try chunks.finish(metadata, geometry: Geometry(metadata), scale: 3), bytes)
}

@main
private enum ExportTests {
    private static let files = FileManager.default

    static func main() {
        do {
            try run()
            print("PNG export destination checks passed")
        } catch let failure as Failure {
            fputs("\(failure.message)\n", stderr)
            exit(1)
        } catch {
            fputs("PNG export test failed with \(type(of: error)) (code \((error as NSError).code))\n", stderr)
            exit(1)
        }
    }

    private static func run() throws {
        let (shot, png) = try fixture()
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let output = root.appendingPathComponent("Test screen.png")
        let original = Data("original".utf8)
        let other = Data("different file".utf8)

        func checkPrivatePNG(_ url: URL) throws {
            try require(Data(contentsOf: url) == png, "The exported bytes differ from the original PNG")
            let attributes = try files.attributesOfItem(atPath: url.path)
            try require(attributes[.posixPermissions] as? Int == 0o600, "The PNG must be owner-only")
        }
        func checkDirectory(_ expected: [URL]) throws {
            let names = try files.contentsOfDirectory(atPath: root.path)
            try require(Set(names) == Set(expected.map(\.lastPathComponent)), "Unexpected or missing files")
        }

        // Cancellation at the last possible moment must leave no public file.
        let fresh = try ScreenshotDestination(output)
        try expect(.stale) {
            try fresh.save(shot) {
                let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                try require(entries.count == 1 && entries[0] != output, "Output visible before approval")
                try checkPrivatePNG(entries[0])
                return false
            }
        }
        try checkDirectory([])
        try fresh.save(shot) { true }
        try checkPrivatePNG(output)
        try checkDirectory([output])

        // An approved replacement keeps the old inode intact until publication.
        try original.write(to: output)
        let replacement = try ScreenshotDestination(output)
        try expect(.stale) { try replacement.save(shot) { false } }
        try require(Data(contentsOf: output) == original, "Cancellation modified the previous file")
        try checkDirectory([output])
        let reader = try FileHandle(forReadingFrom: output)
        defer { try? reader.close() }
        try replacement.save(shot) {
            try require(Data(contentsOf: output) == original, "Replacement was visible too early")
            return true
        }
        try require(reader.readToEnd() == original, "The writer changed the old inode in place")
        try checkPrivatePNG(output)
        try checkDirectory([output])

        // A different file now occupies the name approved for replacement.
        let changed = try ScreenshotDestination(output)
        let moved = root.appendingPathComponent("Moved.png")
        try files.moveItem(at: output, to: moved)
        try other.write(to: output)
        try expect(.destination) { try changed.save(shot) { true } }
        try require(Data(contentsOf: output) == other, "Overwrote a newly substituted file")
        try checkPrivatePNG(moved)
        try checkDirectory([output, moved])

        // Simulate a competing creator after staging, just before the rename.
        let late = root.appendingPathComponent("Late.png")
        let absent = try ScreenshotDestination(late)
        try expect(.destination) {
            try absent.save(shot) {
                try other.write(to: late)
                return true
            }
        }
        try require(Data(contentsOf: late) == other, "Overwrote a competing file")
        try checkDirectory([output, moved, late])

        let link = root.appendingPathComponent("Link.png")
        let linked = try ScreenshotDestination(link)
        try files.createSymbolicLink(at: link, withDestinationURL: output)
        try expect(.destination) { try linked.save(shot) { true } }
        try expect(.destination) { _ = try ScreenshotDestination(link) }
        try expect(.destination) { _ = try ScreenshotDestination(root.appendingPathComponent("Wrong.jpg")) }
        try require(Data(contentsOf: output) == other, "Export followed a symbolic link")
        try checkDirectory([output, moved, late, link])
    }
}
