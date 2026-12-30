import SwiftUI
import UIKit

private struct Setting {
    let id: String
    let title: String
    let signal: Notification.Name
}

private let settings = [
    Setting(id: "reduce_motion", title: "Reduce Motion", signal: UIAccessibility.reduceMotionStatusDidChangeNotification),
    Setting(id: "reduce_transparency", title: "Reduce Transparency", signal: UIAccessibility.reduceTransparencyStatusDidChangeNotification),
    Setting(id: "bold_text", title: "Bold Text", signal: UIAccessibility.boldTextStatusDidChangeNotification),
    Setting(id: "increase_contrast", title: "Increase Contrast", signal: UIAccessibility.darkerSystemColorsStatusDidChangeNotification)
]

private struct Readings {
    let motion, transparency, bold, contrast: Bool

    @MainActor static func uiKit() -> Readings {
        Readings(motion: UIAccessibility.isReduceMotionEnabled,
                 transparency: UIAccessibility.isReduceTransparencyEnabled,
                 bold: UIAccessibility.isBoldTextEnabled,
                 contrast: UIAccessibility.isDarkerSystemColorsEnabled)
    }

    subscript(index: Int) -> String {
        [motion, transparency, bold, contrast][index] ? "On" : "Off"
    }

    // Sixteen distinct colors let an observer compare the rendered panels
    // without inferring a setting from font rasterization or animation timing.
    var color: UIColor {
        let blue: CGFloat = 60 + (bold ? 110 : 0) + (contrast ? 55 : 0)
        return UIColor(red: (motion ? 210 : 40) / 255, green: (transparency ? 190 : 75) / 255,
                       blue: blue / 255, alpha: 1)
    }
}

private struct EnvironmentCard: View {
    @Environment(\.accessibilityReduceMotion) private var motion
    @Environment(\.accessibilityReduceTransparency) private var transparency
    @Environment(\.legibilityWeight) private var weight
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // The hosting controller stays mounted. No UIKit values or explicit
        // environment overrides are passed into this view.
        let readings = Readings(motion: motion, transparency: transparency,
                                bold: weight == .bold, contrast: contrast == .increased)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 11)
                    .fill(Color(uiColor: readings.color))
                    .frame(width: 36, height: 36)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("SwiftUI color")
                    .accessibilityIdentifier("swift_marker")
                Text("SwiftUI").font(.system(size: 20, weight: .semibold))
                Spacer()
                Text("Environment").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            .frame(height: 48)
            ForEach(settings.indices, id: \.self) { index in
                HStack {
                    Text(verbatim: settings[index].title)
                    Spacer()
                    Text(verbatim: readings[index])
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("swift_" + settings[index].id)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .font(.system(size: 16))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(16)
    }
}

@MainActor
private func label(_ text: String, id: String? = nil, size: CGFloat = 16,
                   weight: UIFont.Weight = .regular) -> UILabel {
    let label = UILabel()
    label.text = text
    label.accessibilityIdentifier = id
    label.font = .systemFont(ofSize: size, weight: weight)
    label.adjustsFontSizeToFitWidth = true
    label.minimumScaleFactor = 0.75
    return label
}

private final class Screen: UIViewController {
    private let heading = label("Display access", size: 29, weight: .bold)
    private let card = UIView()
    private let marker = UIView()
    private let titleLabel = label("UIKit", size: 20, weight: .semibold)
    private let changes = label("Changes", size: 13)
    private let names = settings.map { label($0.title) }
    private let values = settings.map { label("", id: $0.id, weight: .semibold) }
    private let totals = settings.map { label("0", id: $0.id + "_changes") }
    private var counts = Array(repeating: 0, count: settings.count)
    private let host = UIHostingController(rootView: EnvironmentCard())
    private let traits = UIView()
    private let weightTitle = label("Text weight", size: 13)
    private let contrastTitle = label("Contrast", size: 13)
    private let legibility = label("", id: "legibility", weight: .semibold)
    private let contrast = label("", id: "contrast", weight: .semibold)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        view.addSubview(heading)
        marker.isAccessibilityElement = true
        marker.accessibilityIdentifier = "marker"
        marker.accessibilityLabel = "UIKit color"
        marker.layer.cornerRadius = 11
        changes.textAlignment = .right
        [marker, titleLabel, changes].forEach(card.addSubview)
        for (i, setting) in settings.enumerated() {
            [names[i], values[i], totals[i]].forEach(card.addSubview)
            values[i].textAlignment = .right
            totals[i].textAlignment = .right
            totals[i].font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
            NotificationCenter.default.addObserver(self, selector: #selector(changed),
                                                   name: setting.signal, object: nil)
        }
        [weightTitle, legibility, contrastTitle, contrast].forEach(traits.addSubview)
        for label in totals + [weightTitle, contrastTitle, changes] { label.textColor = .secondaryLabel }
        addChild(host)
        host.safeAreaRegions = []
        for panel in [card, host.view!, traits] {
            panel.backgroundColor = .secondarySystemGroupedBackground
            panel.layer.cornerRadius = 20
            panel.layer.cornerCurve = .continuous
            view.addSubview(panel)
        }
        host.didMove(toParent: self)
        view.registerForTraitChanges([UITraitLegibilityWeight.self, UITraitAccessibilityContrast.self]) {
            [weak self] (_: UIView, _: UITraitCollection) in self?.readTraits()
        }
        readSettings()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        readTraits()
    }

    @objc private func changed(_ event: Notification) {
        guard let index = settings.firstIndex(where: { $0.signal == event.name }) else { return }
        counts[index] += 1
        totals[index].text = String(counts[index])
        readSettings()
        // Preserve what the getter returned inside the last callback.
        totals[index].accessibilityValue = values[index].text
    }

    private func readSettings() {
        let state = Readings.uiKit()
        marker.backgroundColor = state.color
        for i in settings.indices { values[i].text = state[i] }
    }

    private func readTraits() {
        let traits = view.traitCollection
        switch traits.legibilityWeight {
        case .bold: legibility.text = "Bold"
        case .regular: legibility.text = "Regular"
        default: legibility.text = "Unspecified"
        }
        switch traits.accessibilityContrast {
        case .high: contrast.text = "High"
        case .normal: contrast.text = "Normal"
        default: contrast.text = "Unspecified"
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let area = view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 18, dy: 12)
        guard !area.isEmpty else { return }
        let wide = area.width > area.height
        let width = wide ? (area.width - 12) / 2 : area.width
        let height = wide ? area.height - 126 : (area.height - 138) / 2
        let top = area.minY + 48
        heading.frame = CGRect(x: area.minX, y: area.minY, width: area.width, height: 36)
        card.frame = CGRect(x: area.minX, y: top, width: width, height: height)
        host.view.frame = CGRect(x: wide ? card.frame.maxX + 12 : area.minX,
                                 y: wide ? top : card.frame.maxY + 12, width: width, height: height)
        marker.frame = CGRect(x: 16, y: 22, width: 36, height: 36)
        titleLabel.frame = CGRect(x: 64, y: 16, width: 120, height: 48)
        changes.frame = CGRect(x: width - 96, y: 16, width: 80, height: 48)
        let row = (height - 80) / CGFloat(settings.count)
        for i in settings.indices {
            let y = 64 + row * CGFloat(i)
            names[i].frame = CGRect(x: 16, y: y, width: width - 134, height: row)
            values[i].frame = CGRect(x: width - 114, y: y, width: 50, height: row)
            totals[i].frame = CGRect(x: width - 58, y: y, width: 42, height: row)
        }
        traits.frame = CGRect(x: area.minX, y: area.maxY - 66, width: area.width, height: 66)
        let half = area.width / 2
        weightTitle.frame = CGRect(x: 16, y: 9, width: half - 26, height: 21)
        contrastTitle.frame = weightTitle.frame.offsetBy(dx: half, dy: 0)
        legibility.frame = CGRect(x: 16, y: 31, width: half - 26, height: 25)
        contrast.frame = legibility.frame.offsetBy(dx: half, dy: 0)
    }
}

@objc(CounterScene)
final class DisplayScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = Screen()
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class DisplayAccessApp: UIResponder, UIApplicationDelegate {}
