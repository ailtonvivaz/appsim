import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

struct PacketHeader {
    let count: Int
    let keyframe: Bool

    init(_ bytes: Data, first: Bool) throws {
        guard bytes.count == 13 else { throw ViewerError.video }
        let (length, flag, timestamp) = bytes.withUnsafeBytes {
            ($0.loadUnaligned(as: UInt32.self).littleEndian, $0[4],
             Double(bitPattern: $0.loadUnaligned(fromByteOffset: 5, as: UInt64.self).littleEndian))
        }
        guard (5...(16 * 1024 * 1024)).contains(length), flag <= 1, !first || flag == 1,
              timestamp.isFinite, timestamp >= 0 else { throw ViewerError.video }
        count = Int(length)
        keyframe = flag == 1
    }
}

struct Packet {
    let header: PacketHeader
    let bytes: Data
}

// The encoder emits a four-byte start code for every NAL. AVFoundation
// consumes the parameter sets separately and length-prefixed sample data.
struct AccessUnit {
    private(set) var sps: Data?
    private(set) var pps: Data?
    private(set) var body = Data()

    init(_ data: Data) throws {
        guard data.starts(with: [0, 0, 0, 1]) else { throw ViewerError.video }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start = 4
            var units = 0
            while start < bytes.count {
                units += 1
                guard units <= 1024, bytes[start] & 0x80 == 0 else { throw ViewerError.video }
                var end = start
                while end + 4 <= bytes.count {
                    if bytes[end] == 0, bytes[end + 1] == 0, bytes[end + 2] == 0, bytes[end + 3] == 1 {
                        break
                    }
                    end += 1
                }
                if end + 4 > bytes.count { end = bytes.count }
                guard end > start, end + 4 != bytes.count else { throw ViewerError.video }
                let nal = bytes[start..<end]
                switch bytes[start] & 31 {
                case 7: sps = Data(nal)
                case 8: pps = Data(nal)
                default:
                    withUnsafeBytes(of: UInt32(nal.count).bigEndian) { body.append(contentsOf: $0) }
                    body.append(contentsOf: nal)
                }
                start = end + 4
            }
        }
        guard !body.isEmpty, (sps == nil) == (pps == nil) else { throw ViewerError.video }
    }

    func description() throws -> CMVideoFormatDescription {
        guard let sps, let pps, (4...65535).contains(sps.count), (2...65535).contains(pps.count)
        else { throw ViewerError.video }
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { a in
            pps.withUnsafeBytes { b in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: [a.bindMemory(to: UInt8.self).baseAddress!,
                                           b.bindMemory(to: UInt8.self).baseAddress!],
                    parameterSetSizes: [a.count, b.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { throw ViewerError.video }
        return format
    }
}

struct Picture {
    let sample: CMSampleBuffer
    let pixels: CGSize
    let ink: StatusInk?

    static func supported(_ size: CGSize) -> Bool {
        (1...8192).contains(size.width) && (1...8192).contains(size.height)
            && size.width * size.height <= 16_777_216
    }

}

// Decode once on the video queue. The UI and the headless check both see
// actual pixel buffers, and simulated chrome can inspect the same frame.
final class VideoDecoder {
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    private func decoder(for next: CMVideoFormatDescription) throws -> VTDecompressionSession {
        if let session, let format, CMFormatDescriptionEqual(format, otherFormatDescription: next) {
            return session
        }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: next,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw ViewerError.video }
        format = next
        return session
    }

    func convert(_ packet: Packet, scale: Int) throws -> Picture {
        guard packet.header.count == packet.bytes.count else { throw ViewerError.video }
        let unit = try AccessUnit(packet.bytes)
        guard packet.header.keyframe || unit.sps == nil else { throw ViewerError.video }
        guard let next = packet.header.keyframe ? try unit.description() : format else { throw ViewerError.video }
        let coded = CMVideoFormatDescriptionGetDimensions(next)
        let size = CMVideoFormatDescriptionGetPresentationDimensions(next,
            usePixelAspectRatio: false, useCleanAperture: true)
        guard Picture.supported(CGSize(width: Int(coded.width), height: Int(coded.height))),
              Picture.supported(size) else { throw ViewerError.video }

        var storage: CMBlockBuffer?
        var length = unit.body.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length,
            flags: 0, blockBufferOut: &storage) == noErr, let storage else { throw ViewerError.video }
        let copied = unit.body.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: storage,
                                          offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard copied == noErr else { throw ViewerError.video }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var compressed: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: storage, formatDescription: next,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &length, sampleBufferOut: &compressed) == noErr,
            let compressed else { throw ViewerError.video }

        let decoder = try decoder(for: next)
        var frame: CVImageBuffer?
        // With asynchronous and temporal processing disabled, the callback
        // runs before the decode call returns. The stream has no B-frames.
        let result = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: compressed, flags: [],
            infoFlagsOut: nil, outputHandler: { code, _, image, _, _ in
                if code == noErr { frame = image }
            })
        guard result == noErr, let frame, CVPixelBufferGetWidth(frame) >= Int(size.width),
              CVPixelBufferGetHeight(frame) >= Int(size.height) else { throw ViewerError.video }
        var imageFormat: CMVideoFormatDescription?
        var sample: CMSampleBuffer?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil,
            imageBuffer: frame, formatDescriptionOut: &imageFormat) == noErr, let imageFormat,
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: frame,
            formatDescription: imageFormat, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) == 1 else { throw ViewerError.video }
        let item = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(item, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return Picture(sample: sample, pixels: size, ink: StatusInk.inspect(frame, scale: scale, pixels: size))
    }
}
