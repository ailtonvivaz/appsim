import AppKit

// Exercise the viewer artwork without opening a window or decoding an app.
func checkPhoneShell() throws {
    let shell = PhoneShell()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    for profile in PhoneProfile.allCases {
        let size = profile.portrait
        let radius: CGFloat
        switch profile {
        case .compact: radius = 0
        case .pro15: radius = 55
        case .pro17, .large: radius = 62
        case .tablet11: radius = 18
        }
        for display in [size, CGSize(width: size.height, height: size.width)] {
            let visual: JSON = ["idiom": profile == .tablet11 ? "pad" : "phone",
                                "safeArea": ["top": Double(profile.topInset)]]
            let geometry = try Geometry(["geometry": ["width": Double(display.width),
                                                        "height": Double(display.height),
                                                        "revision": 1, "visual": visual] as JSON])
            let ink = StatusInk.visible(.dark, on: geometry, framed: true, enabled: true)
            guard PhoneProfile(size: display) == profile, (ink != nil) == (profile == .tablet11 || display == size)
            else { throw ViewerError.invalid }
            for scale in 1...3 {
                guard StatusLayout(pixels: geometry.pixels(scale: scale), scale: scale) == geometry.statusLayout
                else { throw ViewerError.invalid }
            }
            if let status = geometry.statusLayout {
                guard status.sampled.contains(status.clock), status.sampled.contains(status.symbols),
                      status.clock.maxX < status.symbols.minX, status.height <= profile.topInset,
                      status.symbols.midY == status.clock.midY, status.width == display.width,
                      (status.cutout != nil) == (profile != .compact && profile != .tablet11)
                else { throw ViewerError.invalid }
                if let island = status.cutout {
                    guard status.sampled.contains(island), status.clock.maxX < island.minX,
                          island.maxX < status.symbols.minX, island.midX == size.width / 2,
                          island.midY == profile.topInset / 2, status.clock.midY == island.midY
                    else { throw ViewerError.invalid }
                } else if profile == .compact {
                    guard status.clock.midX == display.width / 2 else { throw ViewerError.invalid }
                } else {
                    guard status.clock.minX == status.sampled.minX else { throw ViewerError.invalid }
                }
            }
            for scale: CGFloat in [0.5, 1, 2] {
                let rect = CGRect(x: 22, y: 52, width: display.width * scale, height: display.height * scale)
                let projection = Projection(display, inside: rect)
                let clip = shell.layout(projection, framed: true)
                let frame = shell.layer.frame
                guard !shell.layer.isHidden, shell.layer.cornerCurve == .continuous,
                      clip == radius * scale,
                      frame.contains(rect), frame.midX == rect.midX, frame.midY == rect.midY,
                      shell.layer.cornerRadius - clip == rect.minX - frame.minX,
                      frame.minX >= 0, frame.minY >= 0,
                      shell.layout(projection, framed: false) == 0, shell.layer.isHidden
                else { throw ViewerError.invalid }
            }
        }
    }
    let unknown = Projection(CGSize(width: 402, height: 900), inside: CGRect(x: 0, y: 0, width: 402, height: 900))
    guard shell.layout(unknown, framed: true) == 0, shell.layer.isHidden,
          StatusInk.contrast(y: 225, cb: 128, cr: 128, rec709: true) == .dark,
          StatusInk.contrast(y: 24, cb: 128, cr: 128, rec709: false) == .light,
          StatusInk.contrast(y: 63, cb: 102, cr: 240, rec709: true) == .dark,
          StatusInk.contrast(y: 81, cb: 90, cr: 240, rec709: false) == .dark,
          StatusInk.contrast(y: 32, cb: 240, cr: 118, rec709: true) == .light
    else { throw ViewerError.invalid }
}
