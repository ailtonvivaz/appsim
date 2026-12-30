import UIKit

extension UIColor {
    convenience init(rgb: Int) {
        let v = CGFloat(255)
        self.init(red: CGFloat(rgb >> 16) / v, green: CGFloat((rgb >> 8) & 255) / v,
                  blue: CGFloat(rgb & 255) / v, alpha: 1)
    }
}

extension CGContext {
    func gradient(_ values: [Int], height: CGFloat, from: CGFloat = 0) {
        let colors = values.map { UIColor(rgb: $0).cgColor } as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors, locations: nil) else { return }
        drawLinearGradient(gradient, start: CGPoint(x: 0, y: from), end: CGPoint(x: 0, y: from + height),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
}

// A deterministic illustration. Every launch renders the same skyline and tree line.
final class Landscape: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .redraw
        isOpaque = true
    }

    required init?(coder: NSCoder) { fatalError("No storyboard") }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.scaleBy(x: bounds.width / 402, y: bounds.height / 496)
        ctx.gradient([0xffb477, 0xffd692, 0xffe7be], height: 265)
        var seed: UInt64 = 711
        func random() -> CGFloat {
            seed = (seed &* 1664525 &+ 1013904223) & 0xffffffff
            return CGFloat(seed) / 4294967296
        }
        func paint(_ color: Int) { ctx.setFillColor(UIColor(rgb: color).cgColor) }
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        func poly(_ color: Int, _ pts: [(CGFloat, CGFloat)]) {
            paint(color)
            ctx.beginPath()
            for (i, p) in pts.enumerated() {
                if i == 0 { ctx.move(to: point(p.0, p.1)) }
                else { ctx.addLine(to: point(p.0, p.1)) }
            }
            ctx.closePath()
            ctx.fillPath()
        }
        func pine(_ x: CGFloat, _ y: CGFloat, _ h: CGFloat, _ c: Int) {
            paint(c)
            ctx.fill(CGRect(x: x - h * 0.013, y: y - h * 0.91, width: h * 0.026, height: h))
            for n in 0...6 {
                let w = (0.064 + CGFloat(n) * 0.015) * h
                let top = y - h + CGFloat(n) * h * 0.106
                let bottom = top + h * 0.255
                poly(c, [(x,top), (x-w,bottom), (x-w*0.38,bottom-h*0.046),
                         (x,bottom+h*0.008), (x+w*0.36,bottom-h*0.042), (x+w,bottom)])
            }
        }

        paint(0xfff6cb)
        ctx.fillEllipse(in: CGRect(x: 204, y: 91, width: 140, height: 140))
        for (x,y,w,h) in [(0,131,95,2),(36,137,103,2),(354,90,58,2),
                          (331,94,82,1),(160,160,69,2),(120,162,54,1)] {
            ctx.fillEllipse(in: CGRect(x: x, y: y, width: w, height: h))
        }
        // Distant planes, snow in warm light, then the shaded faces of the peaks.
        poly(0xf39964, [(0,212),(68,166),(123,195),(160,183),(202,202),(224,194),
                         (261,213),(289,196),(310,201),(373,156),(402,176),(402,300),(0,300)])
        poly(0xca7460, [(0,180),(42,215),(91,186),(140,220),(161,205),(200,225),
                         (247,196),(285,227),(345,183),(372,204),(402,179),(402,328),(0,328)])
        poly(0x8d5e61, [(0,237),(57,220),(115,172),(142,151),(151,164),(164,166),
                         (199,203),(218,226),(240,232),(264,259),(332,286),(0,312)])
        poly(0xffd6a3, [(59,219),(114,173),(142,151),(152,165),(162,166),(181,187),
                         (163,182),(144,169),(147,184),(128,172),(116,194),(108,188)])
        poly(0x45576a, [(0,224),(40,206),(57,187),(69,190),(114,171),(141,151),
                         (118,199),(94,213),(114,212),(72,274),(0,295)])
        poly(0x675665, [(52,246),(103,209),(84,247),(137,211),(175,248),
                         (195,258),(218,287),(96,308),(12,285)])
        poly(0x3d5360, [(402,185),(369,200),(350,208),(311,246),(298,248),(237,281),
                         (209,309),(402,308)])
        poly(0x28616b, [(0,221),(36,232),(56,250),(94,258),(135,273),(170,279),
                         (221,300),(280,291),(313,278),(365,258),(402,229),(402,333),(0,333)])
        ctx.gradient([0xc5e3cd, 0x54b5aa, 0x197a81, 0x174858], height: 192, from: 302,
                     in: CGRect(x: 0, y: 302, width: 402, height: 194))
        for j in 0..<240 {
            let x = random() * 402
            let y = 304 + 165 * random()
            let w = random() * 32 + 1
            ctx.setAlpha(random()*0.42)
            paint(j % 3 == 0 ? 0xffffff : 0x125965)
            ctx.fillEllipse(in: CGRect(x: x, y: y, width: w, height: 0.5 + random()))
        }
        ctx.setAlpha(1)
        for n in 0...1 {
            ctx.saveGState()
            if n == 1 { ctx.translateBy(x: 402, y: 13); ctx.scaleBy(x: -1, y: 1) }
            poly(0x164851, [(0,259),(75,278),(186,301),(208,311),(167,315),(96,314),(0,335)])
            for i in 0..<127 {
                let x = CGFloat(i) * 1.52
                pine(x, 279+x*0.17, (0.2+random())*(47-x*0.19), 0x164851)
            }
            let a: CGFloat = n == 1 ? 88 : 129
            poly(0x0a3842, [(0,305),(a,346),(a+23,354),(0,376)])
            for i in 0..<84 {
                let x = CGFloat(i) * a / 84
                pine(x, 321+x*0.25, (0.37+random())*(68-x*0.38), 0x0a3842)
            }
            ctx.restoreGState()
        }
        poly(0x0b3942, [(0,369),(36,380),(83,397),(129,429),(170,448),(270,476),
                         (299,438),(342,415),(355,386),(402,356),(402,496),(0,496)])
        for i in 0..<50 {
            let x = random()*133
            let d = (0.19+random()) * (126-x*0.68)
            pine(i % 2 == 0 ? x : 402-x, 390+x*0.59, d, 0x082f38)
        }
        pine(33,414,166,0x082f38)
        pine(380,435,181,0x082f38)
        for (x,y,r) in [(79.0,103.0,8.0),(107.0,115.0,5.0),(122.0,91.0,6.0)] {
            poly(0x344250, [(x-r,y-3),(x-3,y-2),(x,y),(x+4,y-3),(x+r,y-4),
                            (x+4,y-1),(x,y+2),(x-4,y-1)])
        }
    }
}

private extension CGContext {
    func gradient(_ values: [Int], height: CGFloat, from: CGFloat, in rect: CGRect) {
        saveGState()
        clip(to: rect)
        gradient(values, height: height, from: from)
        restoreGState()
    }
}
