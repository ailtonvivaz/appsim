import UIKit

#if SWIFTUI
import SwiftUI

private struct Counter: View {
    @State private var count = 0
    @State private var secret = "fixture-password"

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 24) {
                Rectangle()
                    .fill(count == 0 ? Color.red : count == 1 ? Color.green : Color.blue)
                    .frame(width: 64, height: 64)
                    .accessibilityLabel("Marker")
                    .accessibilityIdentifier("marker")
                Text(String(count)).accessibilityIdentifier("count")
            }
            Button("Increment") { count += 1 }.accessibilityIdentifier("increment")
            Button("No effect") {}.accessibilityIdentifier("inert")
            Button("Disabled") { count += 1 }
                .accessibilityIdentifier("disabled")
                .disabled(true)
            SecureField("Secret", text: $secret)
                .frame(width: 220)
                .accessibilityIdentifier("password")
            Button("Covered") { count += 1 }
                .accessibilityIdentifier("covered")
                .overlay {
                    Rectangle().fill(.gray).onTapGesture {}
                        .accessibilityHidden(true)
                }
        }
        .buttonStyle(.bordered)
    }
}
#elseif VISUAL_PROFILE
/// Query the values when accessibility reads them. A trait change may only
/// invalidate a descendant's layout, leaving its controller's last pass stale.
private final class DisplayMetrics: UILabel {
    var readMetrics: (() -> String?)?

    override var accessibilityLabel: String? {
        get { readMetrics?() ?? super.accessibilityLabel }
        set { super.accessibilityLabel = newValue }
    }
}

/// Render real controls, with the default styling chosen by UIKit. Expose
/// measurements made inside the app independently of the agent's geometry.
private final class VisualProfile: UIViewController {
    private let body = UILabel()
    private let marker = UIView()
    private let toggle = UISwitch()
    private let display = DisplayMetrics()
    private let fixed = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Display"
        view.backgroundColor = .systemBackground
        body.font = .preferredFont(forTextStyle: .body)
        body.adjustsFontForContentSizeCategory = true
        body.text = "Use green marker"
        body.accessibilityIdentifier = "body"
        toggle.accessibilityIdentifier = "toggle"
        toggle.addTarget(self, action: #selector(changed), for: .valueChanged)
        marker.isAccessibilityElement = true
        marker.accessibilityIdentifier = "marker"
        marker.accessibilityLabel = "Marker"
        marker.backgroundColor = .red
        marker.layer.cornerRadius = 10
        marker.translatesAutoresizingMaskIntoConstraints = false
        display.accessibilityIdentifier = "display"
        display.readMetrics = { [weak self] in self?.metrics() }
        display.text = "Display metrics"
        display.font = .preferredFont(forTextStyle: .footnote)
        display.adjustsFontForContentSizeCategory = true
        display.textColor = .secondaryLabel
        display.numberOfLines = 2
        fixed.text = "Fixed text"
        fixed.font = .preferredFont(forTextStyle: .body)
        fixed.adjustsFontForContentSizeCategory = false
        fixed.accessibilityIdentifier = "fixed"
        let row = UIStackView(arrangedSubviews: [marker, body, toggle])
        row.spacing = 16
        row.alignment = .center
        let stack = UIStackView(arrangedSubviews: [row, display, fixed])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let area = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            marker.widthAnchor.constraint(equalToConstant: 44),
            marker.heightAnchor.constraint(equalToConstant: 44),
            stack.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: area.topAnchor, constant: 24)
        ])
    }

    @objc private func changed() {
        marker.backgroundColor = toggle.isOn ? .green : .red
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let screen = view.window?.windowScene?.screen else { return }
        let points = screen.bounds.size
        let text = "\(Int(points.width)) × \(Int(points.height)) points · \(Int(screen.scale))×"
        if display.text != text { display.text = text }
    }

    private func metrics() -> String? {
        guard let window = view.window, let screen = window.windowScene?.screen else { return nil }
        let points = screen.bounds.size
        let pixels = screen.nativeBounds.size
        let insets = window.safeAreaInsets
        let preferred = UIFont.preferredFont(forTextStyle: .body, compatibleWith: body.traitCollection)
        let footnote = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: display.traitCollection)
        let style = body.font.fontDescriptor.object(forKey: .textStyle) as? String
        return [
            "device=\(UIDevice.current.userInterfaceIdiom.rawValue)",
            "trait=\(traitCollection.userInterfaceIdiom.rawValue)",
            "width=\(points.width)", "height=\(points.height)",
            "pixelsX=\(Int(pixels.width))", "pixelsY=\(Int(pixels.height))",
            "scale=\(screen.scale)", "native=\(screen.nativeScale)",
            "display=\(traitCollection.displayScale)", "body=\(body.font.pointSize)",
            "footnote=\(display.font.pointSize)", "preferredNote=\(footnote.pointSize)",
            "fixed=\(fixed.font.pointSize)",
            "preferred=\(preferred.pointSize)", "automatic=\(body.adjustsFontForContentSizeCategory ? 1 : 0)",
            "semantic=\(style == UIFont.TextStyle.body.rawValue ? 1 : 0)",
            "sameface=\(preferred.fontName == body.font.fontName ? 1 : 0)",
            "sliding=\(toggle.style == .sliding ? 1 : 0)",
            "top=\(insets.top)", "left=\(insets.left)",
            "bottom=\(insets.bottom)", "right=\(insets.right)",
            "bar=\(navigationController?.navigationBar.bounds.height ?? 0)"
        ].joined(separator: " ")
    }
}
#else
private final class Counter: UIViewController {
    private let marker = UIView()
    private let value = UILabel()
    private var count = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        marker.isAccessibilityElement = true
        marker.accessibilityLabel = "Marker"
        marker.accessibilityIdentifier = "marker"
        marker.backgroundColor = .red
        marker.frame = CGRect(x: 36, y: 86, width: 64, height: 64)
        view.addSubview(marker)
        value.frame = CGRect(x: 124, y: 86, width: 120, height: 64)
        value.accessibilityIdentifier = "count"
        value.text = "0"
        view.addSubview(value)
        for (index, id) in ["increment", "inert", "disabled"].enumerated() {
            let button = UIButton(type: .system)
            button.frame = CGRect(x: 24, y: 162 + 48 * index, width: 260, height: 44)
            button.setTitle(["Increment", "No effect", "Disabled"][index], for: .normal)
            button.accessibilityIdentifier = id
            button.isEnabled = id != "disabled"
            if id != "inert" {
                button.addTarget(self, action: #selector(increment), for: .touchUpInside)
            }
            view.addSubview(button)
        }
        let secret = UITextField(frame: CGRect(x: 24, y: 306, width: 260, height: 44))
        secret.accessibilityIdentifier = "password"
        secret.isSecureTextEntry = true
        secret.text = "fixture-password"
        view.addSubview(secret)
        let covered = UIButton(type: .system)
        covered.frame = CGRect(x: 24, y: 354, width: 260, height: 44)
        covered.setTitle("Covered", for: .normal)
        covered.accessibilityIdentifier = "covered"
        covered.addTarget(self, action: #selector(increment), for: .touchUpInside)
        view.addSubview(covered)
        let overlay = UIView(frame: CGRect(x: 0, y: 350, width: 400, height: 450))
        overlay.backgroundColor = .lightGray
        view.addSubview(overlay)
    }

    @objc private func increment() {
        count += 1
        value.text = String(count)
        marker.backgroundColor = count == 1 ? .green : .blue
    }
}
#endif

@objc(CounterScene)
final class CounterScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        #if SWIFTUI
        window.rootViewController = UIHostingController(rootView: Counter())
        #elseif VISUAL_PROFILE
        window.rootViewController = UINavigationController(rootViewController: VisualProfile())
        #else
        window.rootViewController = Counter()
        #endif
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class CounterApp: UIResponder, UIApplicationDelegate {}
