import AppKit
import CoreVideo

// Decoration belongs only to the viewer. An app may deliberately draw in
// its safe area, so require a quiet band in the actual decoded frame too.
enum StatusInk: String {
    case dark, light

    static func visible(_ ink: StatusInk?, on surface: Geometry, framed: Bool, enabled: Bool) -> StatusInk? {
        guard framed, enabled, surface.hasStatusArea, let ink else { return nil }
        // An explicit style is meaningful only after the frame passed the
        // occupancy check. It cannot make an occupied status band drawable.
        return surface.preferredStatusInk ?? ink
    }

    // Video luma alone underestimates the contrast of black ink against
    // saturated colors. Compare black and white against linear RGB instead.
    static func contrast(y: Int, cb: Int, cr: Int, rec709: Bool) -> StatusInk {
        func linear(_ channel: Double) -> Double {
            let c = min(1, max(0, channel))
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let level = Double(y - 16) / 219
        let blue = Double(cb - 128) / 224
        let red = Double(cr - 128) / 224
        let r = linear(level + (rec709 ? 1.5748 : 1.402) * red)
        let g = linear(level - (rec709 ? 0.1873 : 0.3441) * blue - (rec709 ? 0.4681 : 0.7141) * red)
        let b = linear(level + (rec709 ? 1.8556 : 1.772) * blue)
        let luminance = r * 0.2126 + g * 0.7152 + b * 0.0722
        return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? .dark : .light
    }

    // Sample the whole region occupied by the clock, camera and radio/battery
    // symbols. Small differences accommodate H.264 quantization. Fail closed
    // for unknown formats, varied backgrounds and pre-existing indicators.
    static func inspect(_ image: CVPixelBuffer, scale: Int, pixels: CGSize? = nil) -> StatusInk? {
        guard (1...3).contains(scale),
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(image) == 2,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let buffer = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        let frame = pixels ?? buffer
        guard frame.width <= buffer.width, frame.height <= buffer.height,
              let layout = StatusLayout(pixels: frame, scale: scale) else { return nil }
        let top = Int(layout.sampled.minY) * scale, bottom = Int(layout.sampled.maxY) * scale
        let left = Int(layout.sampled.minX) * scale
        // Chroma samples cover pairs of columns. Check the whole last pair
        // even if the right edge of the artwork falls on an odd pixel.
        let right = (Int(layout.sampled.maxX) * scale + 1) & ~1
        guard CVPixelBufferGetWidthOfPlane(image, 0) >= right,
              CVPixelBufferGetHeightOfPlane(image, 0) >= bottom,
              CVPixelBufferGetWidthOfPlane(image, 1) * 2 >= right,
              CVPixelBufferGetHeightOfPlane(image, 1) * 2 >= bottom else { return nil }

        func uniform(_ plane: Int, channel: Int) -> Int? {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { return nil }
            let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let step = plane == 0 ? 1 : 2
            guard pitch >= right else { return nil }
            var low: UInt8 = 255, high: UInt8 = 0
            for y in (top / step)..<(bottom / step) {
                let row = base.advanced(by: y * pitch).assumingMemoryBound(to: UInt8.self)
                for x in stride(from: left + channel, to: right, by: step) {
                    low = min(low, row[x])
                    high = max(high, row[x])
                }
                if Int(high) - Int(low) > 4 { return nil }
            }
            return (Int(high) + Int(low)) / 2
        }
        guard let y = uniform(0, channel: 0), let cb = uniform(1, channel: 0),
              let cr = uniform(1, channel: 1) else { return nil }
        let matrix = CVBufferCopyAttachment(image, kCVImageBufferYCbCrMatrixKey, nil) as? String
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String {
            return contrast(y: y, cb: cb, cr: cr, rec709: true)
        }
        let ink = contrast(y: y, cb: cb, cr: cr, rec709: false)
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String { return ink }
        // With no matrix metadata, avoid drawing when the choice is ambiguous.
        return ink == contrast(y: y, cb: cb, cr: cr, rec709: true) ? ink : nil
    }
}

struct StatusLayout: Equatable {
    let idiom: String
    let width: CGFloat
    let sampled: CGRect
    var height: CGFloat { sampled.maxY }
    let cutout: CGRect?
    let clock: CGRect
    let fontSize: CGFloat
    let symbols: CGRect

    init?(size: CGSize) {
        guard let profile = PhoneProfile(size: size), profile == .tablet11 || size == profile.portrait
        else { return nil }
        idiom = profile == .tablet11 ? "pad" : "phone"
        width = size.width
        let midY = profile.topInset / 2
        if profile.hasCutout {
            sampled = CGRect(x: 24, y: 8, width: width - 48, height: 46)
            let island = CGRect(x: width / 2 - 63, y: midY - 18.5, width: 126, height: 37)
            cutout = island
            let sideCenter = island.minX / 2 + 12
            clock = CGRect(x: sideCenter - 32, y: midY - 13, width: 64, height: 26)
            fontSize = 17
            symbols = CGRect(x: width - sideCenter - 38, y: midY - 6.5, width: 76, height: 13)
        } else {
            // A compact phone centers the time. On the tablet it stays at
            // the leading edge in both orientations, clear of the corners.
            let tablet = profile == .tablet11
            let inset: CGFloat = tablet ? 24 : 8
            sampled = CGRect(x: inset, y: 0, width: width - 2 * inset, height: profile.topInset)
            cutout = nil
            clock = CGRect(x: tablet ? inset : width / 2 - 32, y: midY - 10, width: 64, height: 20)
            fontSize = tablet ? 14 : 13
            symbols = CGRect(x: width - inset - 76, y: midY - 6.5, width: 76, height: 13)
        }
    }

    // The decoder sees even H.264 dimensions. Cover only a known logical
    // profile at the negotiated scale, including a tablet turned sideways.
    init?(pixels: CGSize, scale: Int) {
        guard (1...3).contains(scale) else { return nil }
        for profile in PhoneProfile.allCases {
            let size = profile.portrait
            let aligned = CGSize(width: (Int(size.width) * scale) & ~1,
                                 height: (Int(size.height) * scale) & ~1)
            if pixels == aligned { self.init(size: size); return }
            if profile == .tablet11, pixels == CGSize(width: aligned.height, height: aligned.width) {
                self.init(size: CGSize(width: size.height, height: size.width))
                return
            }
        }
        return nil
    }
}

struct StatusArtwork: Equatable {
    let layout: StatusLayout
    let ink: StatusInk
    let time: String

    init?(_ sampled: StatusInk?, on surface: Geometry, framed: Bool, enabled: Bool) {
        guard let layout = surface.statusLayout,
              let ink = StatusInk.visible(sampled, on: surface, framed: framed, enabled: enabled)
        else { return nil }
        self.layout = layout
        self.ink = ink
        time = surface.statusBarTime ?? "9:41"
    }

    // Only the engine supplies time. Never interpret user-provided format
    // strings, infer a host time zone, or advance a paused clock locally.
    static func parseTime(_ value: Any?) -> String? {
        guard let text = value as? String, (4...5).contains(text.utf8.count) else { return nil }
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[1].utf8.count == 2,
              fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(fields[0]), hour < 24, let minute = Int(fields[1]), minute < 60
        else { return nil }
        return text
    }
}

final class Indicators: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var artwork: StatusArtwork? {
        didSet {
            guard artwork != oldValue else { return }
            if (artwork == nil) != (oldValue == nil) { isHidden = artwork == nil }
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let artwork, bounds.height > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let layout = artwork.layout, scale = bounds.height / artwork.layout.height
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: scale, y: scale)
        context.clip(to: layout.sampled)
        if let island = layout.cutout {
            NSColor.black.setFill()
            NSBezierPath(roundedRect: island, xRadius: 18.5, yRadius: 18.5).fill()
        }
        let color = artwork.ink == .dark ? NSColor.black : NSColor.white
        let time = NSAttributedString(string: artwork.time, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: layout.fontSize, weight: .semibold),
            .foregroundColor: color
        ])
        let metrics = time.size()
        time.draw(at: CGPoint(x: layout.clock.midX - metrics.width / 2, y: layout.clock.midY - metrics.height / 2))
        color.setFill()
        color.setStroke()
        context.translateBy(x: layout.symbols.minX, y: layout.symbols.minY)
        for index in 0..<4 {
            let height = CGFloat(index) * 2.5 + 4.5
            let bar = CGRect(x: CGFloat(index) * 4.8, y: 12.5 - height, width: 3.35, height: height)
            NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
        }
        context.setLineWidth(2.45)
        context.setLineCap(.round)
        for radius: CGFloat in [6.1, 10.2] {
            context.addArc(center: CGPoint(x: 32, y: 11.7), radius: radius,
                           startAngle: -.pi * 0.75, endAngle: -.pi * 0.25, clockwise: false)
            context.strokePath()
        }
        NSBezierPath(ovalIn: CGRect(x: 30.3, y: 9, width: 3.4, height: 3.4)).fill()
        color.withAlphaComponent(0.44).setStroke()
        let edge = NSBezierPath(roundedRect: CGRect(x: 48, y: 0.5, width: 24, height: 11.5),
                                xRadius: 3.5, yRadius: 3.5)
        edge.lineWidth = 1
        edge.stroke()
        NSBezierPath(roundedRect: CGRect(x: 49.5, y: 2, width: 21, height: 8.5), xRadius: 2, yRadius: 2).fill()
        color.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: CGRect(x: 73.5, y: 4, width: 2, height: 4.5), xRadius: 1, yRadius: 1).fill()
    }
}
