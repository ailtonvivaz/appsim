import AppKit

// Keep viewer artwork in logical points. Match both dimensions so an
// unfamiliar surface never inherits another profile's mask or cutout.
enum PhoneProfile: CGFloat, CaseIterable {
    case compact = 375, pro15 = 393, pro17 = 402, large = 440, tablet11 = 834

    private var metrics: (height: CGFloat, top: CGFloat, radius: CGFloat, rim: CGFloat) {
        switch self {
        case .compact: return (667, 20, 0, 10)
        case .pro15: return (852, 59, 55, 10)
        case .pro17: return (874, 62, 62, 9)
        case .large: return (956, 62, 62, 9)
        case .tablet11: return (1194, 24, 18, 14)
        }
    }

    var portrait: CGSize {
        CGSize(width: rawValue, height: metrics.height)
    }

    init?(size: CGSize) {
        let portrait = CGSize(width: min(size.width, size.height), height: max(size.width, size.height))
        guard let profile = Self(rawValue: portrait.width), profile.portrait == portrait else { return nil }
        self = profile
    }

    var topInset: CGFloat { metrics.top }
    var displayRadius: CGFloat { metrics.radius }
    var hasCutout: Bool { self == .pro15 || self == .pro17 || self == .large }

    // The illustrative frame has no effect on video or input mapping.
    var surround: CGFloat { metrics.rim }
}

// Place this layer behind the video. The outer edge catches the light and
// the dark glass meets the video along a continuous, concentric curve.
final class PhoneShell {
    let layer = CAGradientLayer()
    private let glass = CALayer()

    init() {
        layer.isHidden = true
        layer.cornerCurve = .continuous
        layer.startPoint = CGPoint(x: 0.16, y: 0)
        layer.endPoint = CGPoint(x: 0.84, y: 1)
        layer.colors = [0.46, 0.26, 0.39, 0.18, 0.34].map { NSColor(white: $0, alpha: 1).cgColor }
        layer.locations = [0, 0.18, 0.54, 0.85, 1]
        layer.borderColor = NSColor(white: 1, alpha: 0.21).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.52
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.shadowRadius = 10
        glass.cornerCurve = .continuous
        glass.backgroundColor = NSColor(white: 0.018, alpha: 1).cgColor
        glass.borderColor = NSColor.black.cgColor
        layer.addSublayer(glass)
    }

    // Returns the video clipping radius. A raw or unrecognized surface gets
    // the entire rectangular video, with no residual rounding or shadow.
    func layout(_ projection: Projection, framed: Bool) -> CGFloat {
        guard framed, let profile = PhoneProfile(size: projection.size), projection.scale > 0 else {
            layer.isHidden = true
            return 0
        }
        let radius = profile.displayRadius * projection.scale
        let rim = min(14, profile.surround * projection.scale)
        let bevel = rim * 0.23
        layer.frame = projection.rect.insetBy(dx: -rim, dy: -rim)
        layer.cornerRadius = radius + rim
        layer.borderWidth = bevel * 0.28
        glass.frame = layer.bounds.insetBy(dx: bevel, dy: bevel)
        glass.cornerRadius = radius + rim - bevel
        glass.borderWidth = bevel * 0.42
        layer.isHidden = false
        return radius
    }
}
