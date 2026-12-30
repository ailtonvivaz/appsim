import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ScreenshotError: Error { case invalid, stale, destination }

struct ScreenshotChunks {
    private static let byteLimit = 16 * 1024 * 1024
    private static let encodedLimit = ((byteLimit + 2) / 3) * 4
    private var next = 0
    private var encoded = Data()

    mutating func append(_ envelope: JSON) throws {
        guard number(envelope["index"]) as? Int == next,
              let part = envelope["chunk"] as? String, (1...65536).contains(part.utf8.count),
              encoded.count + part.utf8.count <= Self.encodedLimit else { throw ScreenshotError.invalid }
        encoded.append(contentsOf: part.utf8)
        next += 1
    }

    func finish(_ metadata: JSON, geometry: Geometry, scale: Int) throws -> Screenshot {
        guard try Geometry(metadata) == geometry else { throw ScreenshotError.stale }
        guard (1...3).contains(scale), number(metadata["scale"]) as? Int == scale,
              let sequence = number(metadata["sequence"]) as? UInt64, sequence > 0,
              let length = number(metadata["length"]) as? Int, (45...Self.byteLimit).contains(length),
              let digest = metadata["sha256"] as? String, hexID(digest, 64),
              encoded.count == (length + 2) / 3 * 4,
              let bytes = Data(base64Encoded: encoded), bytes.count == length,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw ScreenshotError.invalid }
        // Unlike H.264, a PNG retains odd pixel dimensions.
        let pixels = CGSize(width: (geometry.size.width * CGFloat(scale)).rounded(),
                            height: (geometry.size.height * CGFloat(scale)).rounded())
        return try Screenshot(bytes: bytes, pixels: pixels)
    }
}

struct Screenshot {
    let bytes: Data
    let pixels: CGSize

    // Bound the raster before decoding. ImageIO validates the original bytes
    // in memory. Nothing from the viewer or the decoded video is composited.
    fileprivate init(bytes: Data, pixels: CGSize) throws {
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]
        let end: [UInt8] = [0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]
        guard Picture.supported(pixels), bytes.count >= 45, bytes.starts(with: signature),
              bytes.suffix(end.count).elementsEqual(end) else { throw ScreenshotError.invalid }
        let dimensions = bytes.withUnsafeBytes {
            ($0.loadUnaligned(fromByteOffset: 16, as: UInt32.self).bigEndian,
             $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self).bigEndian)
        }
        guard dimensions.0 == Int(pixels.width), dimensions.1 == Int(pixels.height),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == dimensions.0, image.height == dimensions.1,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw ScreenshotError.invalid }
        self.bytes = bytes
        self.pixels = pixels
    }
}

// Pin the chosen directory and remember any file the save panel approved
// for replacement. A failed or canceled save leaves that file untouched.
final class ScreenshotDestination {
    private let directory: Int32
    private let name: String
    private let original: ino_t?

    private static func existing(_ directory: Int32, _ name: String) throws -> ino_t? {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw ScreenshotError.destination }
            return info.st_ino
        }
        guard errno == ENOENT else { throw ScreenshotError.destination }
        return nil
    }

    init(_ url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "png",
              !url.lastPathComponent.contains("/"), !url.path.utf8.contains(0)
        else { throw ScreenshotError.destination }
        name = url.lastPathComponent
        directory = open(url.deletingLastPathComponent().path, O_DIRECTORY | O_CLOEXEC | O_RDONLY)
        guard directory >= 0 else { throw ScreenshotError.destination }
        do { original = try Self.existing(directory, name) }
        catch { close(directory); throw error }
    }

    deinit { close(directory) }

    func save(_ screenshot: Screenshot, stillCurrent: () throws -> Bool) throws {
        let temporary = ".appsim-\(UUID().uuidString).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ScreenshotError.destination }
        var published = false
        defer { if !published { unlinkat(directory, temporary, 0) } }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: screenshot.bytes)
            try file.synchronize()
            try file.close()
        } catch { throw ScreenshotError.destination }
        guard try stillCurrent() else { throw ScreenshotError.stale }
        guard try Self.existing(directory, name) == original else { throw ScreenshotError.destination }
        let flags = original == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(directory, temporary, directory, name, flags) == 0 else { throw ScreenshotError.destination }
        published = true
    }
}
