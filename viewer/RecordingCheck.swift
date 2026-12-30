import AVFoundation
import Darwin
import Foundation
import os

private func recordingImage(_ luma: Int32, _ size: CGSize) throws -> CVPixelBuffer {
    var image: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, Int(size.width), Int(size.height),
              kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &image) == noErr,
          let image, CVPixelBufferLockBaseAddress(image, []) == noErr else { throw ViewerError.invalid }
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    for plane in 0..<2 {
        guard let bytes = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { throw ViewerError.invalid }
        let length = CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane)
        memset(bytes, plane == 0 ? luma : 128, length)
    }
    return image
}

private func waitForRecording(_ condition: () -> Bool) throws {
    let limit = now() + 8
    while !condition() {
        guard now() < limit else { throw ViewerError.invalid }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
}

private func inspectRecording(_ url: URL, pixels: CGSize, seconds: Double,
                              samples: [(time: Double, luma: Int)]) async throws {
    var file = stat()
    guard lstat(url.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
          file.st_mode & 0o777 == 0o600, file.st_nlink == 1, file.st_size > 0,
          file.st_size <= RecordingDestination.byteLimit else { throw ViewerError.invalid }
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let tracks = try await asset.load(.tracks)
    guard tracks.count == 1, let video = tracks.first, video.mediaType == .video,
          try await video.load(.naturalSize) == pixels,
          abs(try await asset.load(.duration).seconds - seconds) < 0.05,
          let format = try await video.load(.formatDescriptions).first,
          CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264,
          let cursor = video.makeSampleCursorAtFirstSampleInDecodeOrder() else { throw ViewerError.invalid }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: video, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    ])
    guard reader.canAdd(output) else { throw ViewerError.invalid }
    reader.add(output)
    guard reader.startReading() else { throw ViewerError.invalid }
    // Decoding can strip sample durations. Inspect the movie's sample table
    // directly for timing and independently read the decoded Y plane.
    for (index, expected) in samples.enumerated() {
        let next = index + 1 < samples.count ? samples[index + 1].time : seconds
        guard abs(cursor.presentationTimeStamp.seconds - expected.time) < 0.05,
              abs(cursor.currentSampleDuration.seconds - (next - expected.time)) < 0.05,
              cursor.stepInDecodeOrder(byCount: 1) == (index + 1 < samples.count ? 1 : 0)
        else { throw ViewerError.invalid }
        guard let sample = output.copyNextSampleBuffer(), let image = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferLockBaseAddress(image, .readOnly) == noErr else { throw ViewerError.invalid }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let offset = Int(pixels.height / 2) * CVPixelBufferGetBytesPerRowOfPlane(image, 0) + Int(pixels.width / 2)
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              abs(Int(base.load(fromByteOffset: offset, as: UInt8.self)) - expected.luma) < 12,
              abs(sample.presentationTimeStamp.seconds - expected.time) < 0.05 else { throw ViewerError.invalid }
    }
    guard output.copyNextSampleBuffer() == nil, reader.status == .completed else { throw ViewerError.invalid }
}

private func checkMovieDestinations(in directory: URL) throws {
    let name = directory.appendingPathComponent("reserved.mov")
    let original = Data("original".utf8)
    try original.write(to: name)
    guard (try? RecordingDestination(name)) == nil,
          (try? RecordingDestination(directory.appendingPathComponent("wrong.png"))) == nil
    else { throw ViewerError.invalid }
    let link = directory.appendingPathComponent("link.mov")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: name)
    guard (try? RecordingDestination(link)) == nil else { throw ViewerError.invalid }
    let late = directory.appendingPathComponent("late.mov")
    try autoreleasepool {
        let destination = try RecordingDestination(late)
        try Data([1]).write(to: destination.temporaryURL)
        try original.write(to: late)
        guard (try? destination.publish()) == nil, try Data(contentsOf: late) == original
        else { throw ViewerError.invalid }
    }
    let over = directory.appendingPathComponent("over.mov")
    try autoreleasepool {
        let destination = try RecordingDestination(over, limit: 3)
        try Data([0, 1, 2, 3]).write(to: destination.temporaryURL)
        guard (try? destination.publish()) == nil, !FileManager.default.fileExists(atPath: over.path)
        else { throw ViewerError.invalid }
    }
    let swapped = directory.appendingPathComponent("swapped.mov")
    try autoreleasepool {
        let destination = try RecordingDestination(swapped)
        try Data([2]).write(to: destination.temporaryURL)
        guard try destination.size() == 1 else { throw ViewerError.invalid }
        try original.write(to: destination.temporaryURL, options: .atomic)
        guard (try? destination.publish()) == nil, !FileManager.default.fileExists(atPath: swapped.path),
              try Data(contentsOf: destination.temporaryURL) == original else { throw ViewerError.invalid }
        try FileManager.default.removeItem(at: destination.temporaryURL)
    }
    guard try Data(contentsOf: name) == original,
          try !FileManager.default.contentsOfDirectory(atPath: directory.path).contains(where: { $0.hasPrefix(".appsim-") })
    else { throw ViewerError.invalid }
}

// No app, display capture, window or audio device. A virtual clock gives the
// last frame a long stationary interval without making the self-test wait.
func recordingSelfTest() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: directory) }
    var time = 0.0
    let recorder = Recording(clock: { time })
    let pixels = CGSize(width: 160, height: 96)
    let source = RecordingSource(Subscription(), pixels)
    let replacement = RecordingSource(Subscription(), pixels)
    let dark = try recordingImage(40, pixels), bright = try recordingImage(200, pixels)
    var states: [Recording.State] = []
    recorder.onChange = { state, _ in states.append(state) }
    recorder.receive(dark, from: source)
    let movie = directory.appendingPathComponent("motion.mov")
    let still = directory.appendingPathComponent("still.mov")
    recorder.start(to: movie, from: replacement)
    guard recorder.state == .idle, try files.contentsOfDirectory(atPath: directory.path).isEmpty
    else { throw ViewerError.invalid }
    states.removeAll()
    recorder.start(to: movie, from: source)
    // Do not service the main queue yet. Only the most recent pending frame
    // should survive this burst while the writer is opening its file.
    for tick in 1...100 {
        time = Double(tick) / 100
        recorder.receive(dark, from: source)
    }
    time = 1.25
    recorder.receive(bright, from: source)
    try waitForRecording { recorder.state != .starting }
    guard recorder.state == .recording, !files.fileExists(atPath: movie.path) else { throw ViewerError.invalid }
    time = 4
    recorder.receive(dark, from: replacement)
    var completions = 0
    recorder.stop { completions += 1 }
    recorder.stop { completions += 1 }
    try waitForRecording { recorder.state == .idle }
    guard states == [.starting, .recording, .finishing, .idle], completions == 2 else { throw ViewerError.invalid }
    recorder.start(to: still, from: replacement)
    try waitForRecording { recorder.state != .starting }
    guard recorder.state == .recording else { throw ViewerError.invalid }
    time += 601 // No incoming frame or user action to stop a silent stream.
    try waitForRecording { recorder.state == .idle }
    guard try Set(files.contentsOfDirectory(atPath: directory.path)) == ["motion.mov", "still.mov"]
    else { throw ViewerError.invalid }

    let result = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    Task.detached {
        do {
            try await inspectRecording(movie, pixels: pixels, seconds: 4, samples: [(0, 40), (1.25, 200)])
            try await inspectRecording(still, pixels: pixels, seconds: 600, samples: [(0, 40)])
            result.withLock { $0 = true }
        } catch { result.withLock { $0 = false } }
    }
    try waitForRecording { result.withLock { $0 != nil } }
    guard result.withLock({ $0 == true }) else { throw ViewerError.invalid }
    try checkMovieDestinations(in: directory)
}
