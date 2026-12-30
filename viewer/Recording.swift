import AVFoundation
import Darwin
import Foundation

private enum RecordingError: Error {
    case destination, exists, encoding, tooLarge

    var message: String {
        switch self {
        case .exists: return "Choose a new movie name"
        case .destination: return "Couldn’t save movie"
        case .encoding: return "Couldn’t record video"
        case .tooLarge: return "Movie exceeded 512 MiB"
        }
    }
}

// AVAssetWriter takes a URL, not an open file. Give it an empty private
// directory on the chosen volume. Pin both directories and the movie while
// writing, then publish only a complete file, with exclusive rename.
final class RecordingDestination {
    static let byteLimit: Int64 = 512 * 1024 * 1024
    private let limit: Int64
    private let parent: URL
    private let name: String
    private let folder = ".appsim-\(UUID().uuidString)"
    private let file = "video.mov"
    private let directory: Int32
    private let staging: Int32
    private var movie: Int32 = -1
    private var published = false
    var temporaryURL: URL { parent.appendingPathComponent(folder).appendingPathComponent(file) }

    init(_ url: URL, limit: Int64 = RecordingDestination.byteLimit) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "mov", url.path.hasPrefix("/"),
              !url.hasDirectoryPath, !url.lastPathComponent.contains("/"), !url.path.utf8.contains(0),
              url.host == nil || url.host == "" || url.host == "localhost", (1...Self.byteLimit).contains(limit)
        else { throw RecordingError.destination }
        self.limit = limit
        parent = url.deletingLastPathComponent()
        name = url.lastPathComponent
        directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw RecordingError.destination }
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            close(directory)
            throw RecordingError.exists
        }
        guard errno == ENOENT, mkdirat(directory, folder, 0o700) == 0 else {
            close(directory)
            throw RecordingError.destination
        }
        let opened = openat(directory, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0, fstat(opened, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700,
              fstatat(opened, file, &info, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT else {
            if opened >= 0 { close(opened) }
            unlinkat(directory, folder, AT_REMOVEDIR)
            close(directory)
            throw RecordingError.destination
        }
        staging = opened
        guard matches(directory, in: AT_FDCWD, at: parent.path),
              matches(staging, in: directory, at: folder)
        else { throw RecordingError.destination }
    }

    private func matches(_ fd: Int32, in owner: Int32, at path: String) -> Bool {
        var pinned = stat(), current = stat()
        return fstat(fd, &pinned) == 0 && fstatat(owner, path, &current, AT_SYMLINK_NOFOLLOW) == 0
            && pinned.st_dev == current.st_dev && pinned.st_ino == current.st_ino
    }

    deinit {
        if !published, movie < 0 || matches(movie, in: staging, at: file) {
            unlinkat(staging, file, 0)
        }
        if movie >= 0 { close(movie) }
        if matches(staging, in: directory, at: folder) { unlinkat(directory, folder, AT_REMOVEDIR) }
        close(staging)
        close(directory)
    }

    // The writer can defer creating its output until the first sample.
    func size() throws -> Int64 {
        guard matches(directory, in: AT_FDCWD, at: parent.path),
              matches(staging, in: directory, at: folder) else { throw RecordingError.destination }
        if movie < 0 {
            movie = openat(staging, file, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if movie < 0 && errno == ENOENT { return 0 }
        }
        var info = stat()
        guard movie >= 0, fstat(movie, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, matches(movie, in: staging, at: file),
              (info.st_mode & 0o777 == 0o600 || fchmod(movie, 0o600) == 0)
        else { throw RecordingError.destination }
        guard info.st_size <= limit else { throw RecordingError.tooLarge }
        return info.st_size
    }

    func publish() throws {
        let length = try size()
        guard !published, length > 0, fsync(movie) == 0, try size() == length
        else { throw RecordingError.destination }
        guard renameatx_np(staging, file, directory, name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? RecordingError.exists : RecordingError.destination
        }
        published = true
        if matches(staging, in: directory, at: folder) { unlinkat(directory, folder, AT_REMOVEDIR) }
    }
}

// The incoming stream can be silent indefinitely and a new recording can
// start between keyframes. Use the already decoded app pixels. No pre-roll,
// display layer, desktop capture, simulated indicators or audio enter the file.
private final class MovieWriter {
    private let destination: RecordingDestination
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var previous: CVPixelBuffer
    private var start = CMTime.zero
    private var nextSizeCheck = 0.0

    init(url: URL, image: CVPixelBuffer, pixels: CGSize) throws {
        previous = image
        destination = try RecordingDestination(url)
        writer = try AVAssetWriter(outputURL: destination.temporaryURL, fileType: .mov)
        let bitrate = min(6_000_000, max(750_000, Int(pixels.width * pixels.height * 2)))
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(pixels.width), AVVideoHeightKey: Int(pixels.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate, AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: 2
            ] as [String: Any]
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw RecordingError.encoding }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw RecordingError.encoding }
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.encoding }
        writer.startSession(atSourceTime: .zero)
        _ = try destination.size()
    }

    deinit {
        if writer.status == .writing { writer.cancelWriting() }
    }

    // Delay each sample until its duration is known. In particular a static
    // app needs just one image with the full elapsed recording duration.
    private func append(until end: CMTime) throws {
        var timing = CMSampleTimingInfo(duration: end - start, presentationTimeStamp: start,
                                        decodeTimeStamp: .invalid)
        var format: CMVideoFormatDescription?
        var sample: CMSampleBuffer?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: previous,
                    formatDescriptionOut: &format) == noErr, let format,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: previous,
                    formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { throw RecordingError.encoding }
        let deadline = now() + 1
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing, now() < deadline else { throw RecordingError.encoding }
            usleep(4_000)
        }
        guard input.append(sample) else { throw RecordingError.encoding }
        start = end
    }

    func advance(to image: CVPixelBuffer, at elapsed: TimeInterval) throws -> Bool {
        let time = CMTime(value: Int64(elapsed * 600), timescale: 600)
        if time > start { try append(until: time) }
        previous = image
        guard elapsed >= nextSizeCheck else { return false }
        nextSizeCheck = elapsed + 0.5
        // Reserve room for buffered frames and the QuickTime index. Verify
        // the exact byte limit after finalization as well.
        return try destination.size() >= RecordingDestination.byteLimit - 8 * 1024 * 1024
    }

    func finish(after elapsed: TimeInterval) throws {
        let end = max(start + CMTime(value: 1, timescale: 600),
                      CMTime(seconds: elapsed, preferredTimescale: 600))
        try append(until: end)
        writer.endSession(atSourceTime: end)
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 5) == .success, writer.status == .completed
        else { throw RecordingError.encoding }
        try destination.publish()
    }
}

struct RecordingSource: Equatable {
    let subscription: Subscription
    let pixels: CGSize

    init(_ subscription: Subscription, _ pixels: CGSize) {
        self.subscription = subscription
        self.pixels = pixels
    }

    init(_ screen: DisplayedScreen) {
        self.init(screen.subscription, screen.geometry.pixels(scale: screen.scale))
    }
}

// All calls and notifications are on the main thread. A serial worker owns
// the writer. Keep just one pending frame while it handles an earlier one.
final class Recording {
    enum State { case idle, starting, recording, finishing }

    private(set) var state: State = .idle
    var onChange: ((State, String?) -> Void)?
    private static let maximumDuration: TimeInterval = 600
    private let clock: () -> TimeInterval
    private let queue = DispatchQueue(label: "appsim.viewer.recording", qos: .userInitiated)
    private var writer: MovieWriter? // worker only
    private var displayed: (RecordingSource, CVPixelBuffer)?
    private var source: RecordingSource?
    private var pending: (CVPixelBuffer, TimeInterval)?
    private var timer: DispatchSourceTimer?
    private var started: TimeInterval = 0
    private var duration: TimeInterval = 0
    private var busy = false
    private var saved = ""
    private var waiters: [() -> Void] = []

    init(clock: @escaping () -> TimeInterval = now) { self.clock = clock }

    func receive(_ picture: Picture, on screen: DisplayedScreen) {
        let source = RecordingSource(screen)
        let image = picture.pixels == source.pixels ? CMSampleBufferGetImageBuffer(picture.sample) : nil
        receive(image, from: source)
    }

    func receive(_ image: CVPixelBuffer?, from incoming: RecordingSource) {
        guard let image, incoming.subscription.active, Picture.supported(incoming.pixels),
              CVPixelBufferGetWidth(image) >= Int(incoming.pixels.width),
              CVPixelBufferGetHeight(image) >= Int(incoming.pixels.height) else {
            displayed = nil
            stop()
            return
        }
        displayed = (incoming, image)
        guard state == .starting || state == .recording else { return }
        guard incoming == source else { return finish("Recording saved (screen changed)") }
        let time = clock() - started
        guard time < Self.maximumDuration else { return finish("Recording saved (10 min limit)") }
        pending = (image, max(0, time))
        pump()
    }

    func start(to url: URL, on screen: DisplayedScreen) {
        start(to: url, from: RecordingSource(screen))
    }

    func start(to url: URL, from requested: RecordingSource) {
        guard state == .idle else { return }
        guard let (visible, initial) = displayed, visible == requested, visible.subscription.active else {
            onChange?(.idle, "Screen changed. Try again.")
            return
        }
        source = visible
        started = clock()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.source?.subscription.active != true { self.finish("Recording saved (stream ended)") }
            else if self.clock() - self.started >= Self.maximumDuration { self.finish("Recording saved (10 min limit)") }
        }
        timer.resume()
        busy = true
        state = .starting
        onChange?(state, nil)
        queue.async {
            do {
                self.writer = try MovieWriter(url: url, image: initial, pixels: visible.pixels)
                DispatchQueue.main.async { self.ready(limit: false) }
            } catch { self.failed(error) }
        }
    }

    func stop(_ completion: (() -> Void)? = nil) {
        guard state != .idle else { completion?(); return }
        if let completion { waiters.append(completion) }
        finish("Recording saved")
    }

    private func finish(_ message: String) {
        guard state == .starting || state == .recording else { return }
        duration = min(Self.maximumDuration, max(0, clock() - started))
        saved = message
        timer?.cancel()
        timer = nil
        state = .finishing
        onChange?(state, nil)
        pump()
    }

    private func pump() {
        guard !busy else { return }
        if let (image, time) = pending {
            busy = true
            pending = nil
            queue.async {
                do {
                    guard let writer = self.writer else { throw RecordingError.encoding }
                    let limit = try writer.advance(to: image, at: time)
                    DispatchQueue.main.async { self.ready(limit: limit) }
                } catch { self.failed(error) }
            }
        } else if state == .finishing {
            busy = true
            let elapsed = duration, message = saved
            queue.async {
                do {
                    guard let writer = self.writer else { throw RecordingError.encoding }
                    try writer.finish(after: elapsed)
                    self.writer = nil
                    DispatchQueue.main.async { self.complete(message) }
                } catch { self.failed(error) }
            }
        }
    }

    private func ready(limit: Bool) {
        busy = false
        if state == .starting {
            state = .recording
            onChange?(state, nil)
        }
        if limit {
            pending = nil
            finish("Recording saved (size limit)")
        }
        pump()
    }

    private func failed(_ error: Error) {
        writer = nil
        let message = (error as? RecordingError ?? .encoding).message
        DispatchQueue.main.async { self.complete(message) }
    }

    private func complete(_ message: String) {
        timer?.cancel()
        timer = nil
        source = nil
        pending = nil
        busy = false
        let callbacks = waiters
        waiters.removeAll()
        state = .idle
        onChange?(state, message)
        callbacks.forEach { $0() }
    }
}
