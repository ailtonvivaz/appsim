// Private companion of record_audio.py. Preserve the bridge's timed H.264
// access units and encode the aligned mono PCM once as AAC in a QuickTime file.
import AVFoundation
import Foundation

private struct Frame: Decodable {
    let seconds: Double
    let size: Int
    let key: Bool
}

private struct Capture: Decodable {
    let duration: Int
    let sampleRate: Int
    let frames: [Frame]
    let sps: Data
    let pps: Data
}

private enum Failure: Error {
    case invalidCapture, invalidOutput, timedOut, writer(String, Int, Int), media(OSStatus)
}

private func check(_ status: OSStatus) throws {
    if status != noErr { throw Failure.media(status) }
}

private func h264Format(_ capture: Capture) throws -> CMFormatDescription {
    var format: CMFormatDescription?
    try capture.sps.withUnsafeBytes { sps in
        try capture.pps.withUnsafeBytes { pps in
            guard let s = sps.baseAddress, let p = pps.baseAddress else { throw Failure.invalidCapture }
            var pointers = [s.assumingMemoryBound(to: UInt8.self), p.assumingMemoryBound(to: UInt8.self)]
            var sizes = [sps.count, pps.count]
            try check(CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: 2,
                parameterSetPointers: &pointers, parameterSetSizes: &sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &format))
        }
    }
    guard let format else { throw Failure.invalidCapture }
    return format
}

private func pcmFormat(_ rate: Int) throws -> CMFormatDescription {
    var stream = AudioStreamBasicDescription(
        mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
        mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var format: CMFormatDescription?
    try check(CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: &stream, layoutSize: 0, layout: nil,
        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format))
    guard let format else { throw Failure.invalidCapture }
    return format
}

private func sample(_ data: Data, format: CMFormatDescription, count: Int, pts: CMTime,
                    duration: CMTime, key: Bool = true) throws -> CMSampleBuffer {
    var block: CMBlockBuffer?
    try check(CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
        dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block))
    guard let block else { throw Failure.invalidCapture }
    try data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { throw Failure.invalidCapture }
        try check(CMBlockBufferReplaceDataBytes(
            with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count))
    }
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var size = data.count / count
    var result: CMSampleBuffer?
    try check(CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
        sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &result))
    guard let result else { throw Failure.invalidCapture }
    if !key {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true),
              let first = CFArrayGetValueAtIndex(attachments, 0) else { throw Failure.invalidCapture }
        let attributes = unsafeBitCast(first, to: CFMutableDictionary.self)
        CFDictionarySetValue(attributes, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return result
}

private func mux(_ capture: Capture, _ video: Data, _ pcm: Data, _ output: URL) throws {
    guard (1...8).contains(capture.duration), [44100, 48000].contains(capture.sampleRate),
          (1...512).contains(capture.frames.count), capture.frames.first?.key == true,
          capture.frames.first?.seconds == 0, !capture.sps.isEmpty, !capture.pps.isEmpty,
          video.count <= 32 * 1024 * 1024, pcm.count == 2 * capture.sampleRate * capture.duration
    else { throw Failure.invalidCapture }
    let videoFormat = try h264Format(capture)
    let audioFormat = try pcmFormat(capture.sampleRate)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    func failure(_ stage: String) -> Failure {
        let error = writer.error as NSError?
        let underlying = error?.userInfo[NSUnderlyingErrorKey] as? NSError
        return .writer(stage, error?.code ?? 0, underlying?.code ?? 0)
    }
    let picture = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
    let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: capture.sampleRate,
        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000,
    ], sourceFormatHint: audioFormat)
    guard writer.canAdd(picture), writer.canAdd(sound) else { throw failure("inputs") }
    writer.add(picture)
    writer.add(sound)
    guard writer.startWriting() else { throw failure("start") }
    writer.startSession(atSourceTime: .zero)
    let rate = CMTimeScale(capture.sampleRate)
    let end = CMTime(value: Int64(capture.duration), timescale: 1)
    let deadline = ProcessInfo.processInfo.systemUptime + 20
    var index = 0, byte = 0, frame = 0
    // Drain whichever track has room. A writer can withhold one input until
    // the other advances, particularly with a long static video frame.
    while index < capture.frames.count || frame < pcm.count / 2 {
        guard writer.status == .writing else { throw failure("writing") }
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
        var progressed = false
        if index < capture.frames.count && picture.isReadyForMoreMediaData {
            let unit = capture.frames[index]
            let time = CMTime(seconds: unit.seconds, preferredTimescale: 60000)
            let next = index + 1 == capture.frames.count ? end :
                CMTime(seconds: capture.frames[index + 1].seconds, preferredTimescale: 60000)
            guard unit.size > 0, unit.size <= video.count - byte, next > time, next <= end
            else { throw Failure.invalidCapture }
            let buffer = try sample(video[byte..<(byte + unit.size)], format: videoFormat,
                                    count: 1, pts: time, duration: next - time, key: unit.key)
            guard picture.append(buffer) else { throw failure("append video") }
            byte += unit.size
            index += 1
            if index == capture.frames.count { picture.markAsFinished() }
            progressed = true
        }
        if frame < pcm.count / 2 && sound.isReadyForMoreMediaData {
            let count = min(2048, pcm.count / 2 - frame)
            let buffer = try sample(pcm[(2 * frame)..<(2 * (frame + count))], format: audioFormat,
                                    count: count, pts: CMTime(value: Int64(frame), timescale: rate),
                                    duration: CMTime(value: 1, timescale: rate))
            guard sound.append(buffer) else { throw failure("append audio") }
            frame += count
            if frame == pcm.count / 2 { sound.markAsFinished() }
            progressed = true
        }
        if !progressed { Thread.sleep(forTimeInterval: 0.002) }
    }
    guard byte == video.count else { throw Failure.invalidCapture }
    writer.endSession(atSourceTime: end)
    let complete = DispatchSemaphore(value: 0)
    writer.finishWriting { complete.signal() }
    guard complete.wait(timeout: .now() + 20) == .success else { throw Failure.timedOut }
    guard writer.status == .completed else { throw failure("finish") }
}

// Decode both tracks in memory without playing the movie. In particular,
// verify every passthrough access unit kept its original presentation time.
private func verify(_ output: URL, _ capture: Capture) throws {
    let asset = AVURLAsset(url: output)
    guard let picture = asset.tracks(withMediaType: .video).first,
          let sound = asset.tracks(withMediaType: .audio).first,
          let avc = picture.formatDescriptions.first, let aac = sound.formatDescriptions.first,
          CMFormatDescriptionGetMediaSubType(avc as! CMFormatDescription) == kCMVideoCodecType_H264,
          CMFormatDescriptionGetMediaSubType(aac as! CMFormatDescription) == kAudioFormatMPEG4AAC,
          abs(picture.timeRange.start.seconds - sound.timeRange.start.seconds) < 0.05,
          abs(picture.timeRange.duration.seconds - Double(capture.duration)) < 0.05,
          abs(sound.timeRange.duration.seconds - Double(capture.duration)) < 0.05
    else { throw Failure.invalidOutput }
    let videoReader = try AVAssetReader(asset: asset)
    let images = AVAssetReaderTrackOutput(track: picture, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ])
    guard videoReader.canAdd(images) else { throw Failure.invalidOutput }
    videoReader.add(images)
    guard videoReader.startReading() else { throw Failure.invalidOutput }
    var decodedFrames = 0
    while let sample = images.copyNextSampleBuffer() {
        guard decodedFrames < capture.frames.count, CMSampleBufferGetImageBuffer(sample) != nil,
              abs(sample.presentationTimeStamp.seconds - capture.frames[decodedFrames].seconds) < 0.005
        else { throw Failure.invalidOutput }
        decodedFrames += 1
    }
    guard videoReader.status == .completed, decodedFrames == capture.frames.count
    else { throw Failure.invalidOutput }
    let reader = try AVAssetReader(asset: asset)
    let decoded = AVAssetReaderTrackOutput(track: sound, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ])
    guard reader.canAdd(decoded) else { throw Failure.invalidOutput }
    reader.add(decoded)
    guard reader.startReading() else { throw Failure.invalidOutput }
    var peak = 0, frames = 0
    while let sample = decoded.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure.invalidOutput }
        let bytes = CMBlockBufferGetDataLength(block)
        guard bytes > 0 && bytes % 2 == 0 && bytes <= 1_048_576 else { throw Failure.invalidOutput }
        var values = [Int16](repeating: 0, count: bytes / 2)
        try values.withUnsafeMutableBytes { data in
            try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes,
                                                destination: data.baseAddress!))
        }
        for value in values { peak = max(peak, abs(Int(value))) }
        frames += values.count
    }
    guard reader.status == .completed, peak > 0, abs(frames - capture.duration * capture.sampleRate) < 4096
    else { throw Failure.invalidOutput }
    let report: [String: Any] = [
        "video_codec": "h264", "audio_codec": "aac", "video_frames": decodedFrames,
        "sample_rate": capture.sampleRate, "decoded_frames": frames, "peak": peak,
        "video_seconds": picture.timeRange.duration.seconds, "audio_seconds": sound.timeRange.duration.seconds,
    ]
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report))
}

do {
    guard CommandLine.arguments.count == 2 else { throw Failure.invalidCapture }
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let capture = try JSONDecoder().decode(Capture.self,
        from: Data(contentsOf: directory.appendingPathComponent("capture.json")))
    let video = try Data(contentsOf: directory.appendingPathComponent("video.avcc"), options: .mappedIfSafe)
    let pcm = try Data(contentsOf: directory.appendingPathComponent("audio.pcm"))
    let output = directory.appendingPathComponent("recording.mov")
    try mux(capture, video, pcm, output)
    try verify(output, capture)
} catch {
    FileHandle.standardError.write(Data("Movie creation failed (\(error))\n".utf8))
    exit(1)
}
