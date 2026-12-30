import UIKit

@main final class HikeApp: UIResponder, UIApplicationDelegate {}

@objc(HikeScene)
final class HikeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = HikeViewController()
        self.window = window
        window.makeKeyAndVisible()
    }
}

final class HikeViewController: UIViewController {
    private let artwork = Landscape()
    private let detail = UIView()
    private let bookmark = UIButton(type: .custom)
    private let graph = Elevation()
    private var saved = false
    private let ink = UIColor(rgb: 0x142e31)

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .white
        artwork.isAccessibilityElement = true
        artwork.accessibilityLabel = "Sunrise over an alpine lake"
        view.addSubview(artwork)
        detail.backgroundColor = .white
        detail.layer.cornerCurve = .continuous
        detail.layer.cornerRadius = 34
        detail.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.addSubview(detail)
        bookmark.accessibilityIdentifier = "save-hike"
        bookmark.layer.cornerCurve = .continuous
        bookmark.layer.cornerRadius = 21
        bookmark.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        updateButton()

        let place = text("NORTH CASCADES", 12, .bold, color: 0x55716b)
        place.attributedText = NSAttributedString(string: "NORTH CASCADES", attributes: [.kern: 2.0])
        let name = text("Lake Aurora", 39, .bold)
        name.accessibilityIdentifier = "hike-title"
        let stats = row([
            column([text("Distance", 14, .medium, color: 0x6c797a), text("8.4 km", 21, .semibold)], gap: 6),
            column([text("Ascent", 14, .medium, color: 0x6c797a), text("420 m", 21, .semibold)], gap: 6),
            column([text("Time", 14, .medium, color: 0x6c797a), text("2h 40m", 21, .semibold)], gap: 6)
        ])
        let title = column([place, name], gap: 4)
        let stack = column([title, stats, graph, bookmark], gap: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        detail.addSubview(stack)
        stack.setCustomSpacing(24, after: title)
        graph.isAccessibilityElement = true
        graph.accessibilityLabel = "Elevation profile"
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: detail.leadingAnchor, constant: 27),
            stack.trailingAnchor.constraint(equalTo: detail.trailingAnchor, constant: -27),
            stack.topAnchor.constraint(equalTo: detail.topAnchor, constant: 33),
            stack.bottomAnchor.constraint(equalTo: detail.bottomAnchor, constant: -53),
            bookmark.heightAnchor.constraint(equalToConstant: 58)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        let split = min(size.height * 0.52, size.height - 407)
        artwork.frame = CGRect(x: 0, y: 0, width: size.width, height: split + 42)
        detail.frame = CGRect(x: 0, y: split, width: size.width, height: size.height - split)
    }

    private func text(_ value: String, _ size: CGFloat, _ weight: UIFont.Weight,
                      color: Int = 0x142e31) -> UILabel {
        let item = UILabel()
        item.text = value
        item.font = .systemFont(ofSize: size, weight: weight)
        item.textColor = UIColor(rgb: color)
        return item
    }

    private func row(_ items: [UIView]) -> UIStackView {
        let row = UIStackView(arrangedSubviews: items)
        row.distribution = .fillEqually
        return row
    }

    private func column(_ items: [UIView], gap: CGFloat) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: items)
        stack.axis = .vertical
        stack.spacing = gap
        return stack
    }

    @objc private func toggle() {
        saved.toggle()
        updateButton()
    }

    private func updateButton() {
        let title = saved ? "Hike saved" : "Save hike"
        var style = UIButton.Configuration.plain()
        style.image = UIImage(systemName: saved ? "checkmark" : "bookmark",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        style.imagePadding = 9
        style.baseForegroundColor = .white
        style.attributedTitle = AttributedString(title, attributes: AttributeContainer([
            .font: UIFont.systemFont(ofSize: 18, weight: .semibold)
        ]))
        bookmark.configuration = style
        bookmark.accessibilityLabel = title
        bookmark.backgroundColor = saved ? UIColor(rgb: 0x167459) : ink
    }
}

private final class Elevation: UIView {
    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(rect)
        ctx.setFillColor(UIColor(rgb: 0xe7eeeb).cgColor)
        for f: CGFloat in [0.24, 0.52, 0.8] {
            ctx.fill(CGRect(x: 0, y: rect.height * f, width: rect.width, height: 0.7))
        }
        let values: [CGFloat] = [0,4,5,9,10,9,13,14,21,19,23,22,30,34,32,37,35,43,45,40,39,32,33,25,27,22,23,21,16,14,16,13,7,8,3,0]
        let line = UIBezierPath()
        for (idx, level) in values.enumerated() {
            let x = CGFloat(idx) * rect.width / CGFloat(values.count - 1)
            let y = rect.height * (0.87 - level / 60)
            if idx == 0 { line.move(to: CGPoint(x: x, y: y)) }
            else { line.addLine(to: CGPoint(x: x, y: y)) }
        }
        let area = UIBezierPath(cgPath: line.cgPath)
        area.addLine(to: CGPoint(x: rect.width, y: rect.height))
        area.addLine(to: CGPoint(x: 0, y: rect.height))
        area.close()
        ctx.saveGState()
        area.addClip()
        ctx.gradient([0xb1ded2, 0xf6fbfa], height: rect.height)
        ctx.restoreGState()
        UIColor(rgb: 0x23836d).setStroke()
        line.lineWidth = 2.5
        line.lineJoinStyle = .round
        line.stroke()
    }
}
