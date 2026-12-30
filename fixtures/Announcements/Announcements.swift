import Accessibility
import UIKit

private final class AnnouncementScreen: UIViewController {
    private let state = UILabel()
    private var prepared: AccessibilityNotification.Announcement?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        state.text = "Ready"
        state.textAlignment = .center
        state.accessibilityIdentifier = "state"
        let stack = UIStackView(arrangedSubviews: [state])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let area = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: area.topAnchor, constant: 16),
            state.heightAnchor.constraint(equalToConstant: 40),
        ])
        for (id, title) in [
            ("quiet", "Update the label"), ("create", "Prepare only"), ("layout", "Layout change"),
            ("instant", "Plain string"), ("styled", "Styled string"), ("swift", "Swift notification"),
            ("delayed", "Schedule one"), ("burst", "Post three"), ("bytes", "Text boundaries"),
            ("invalid", "Invalid strings"), ("flood", "Fill history"),
        ] {
            let button = UIButton(configuration: .tinted())
            button.accessibilityIdentifier = id
            button.setTitle(title, for: .normal)
            button.heightAnchor.constraint(equalToConstant: 46).isActive = true
            button.addTarget(self, action: #selector(performAction(_:)), for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
    }

    private func post(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message as NSString)
    }

    @objc private func performAction(_ button: UIButton) {
        guard let id = button.accessibilityIdentifier else { return }
        switch id {
        case "quiet":
            break
        case "create":
            prepared = AccessibilityNotification.Announcement("Swift notice")
        case "layout":
            UIAccessibility.post(notification: .layoutChanged, argument: state)
        case "instant":
            post("Sample chime · one")
        case "styled":
            let text = NSAttributedString(string: "Tone café", attributes: [
                .foregroundColor: UIColor.systemTeal,
                NSAttributedString.Key("TestAttribute"): "Attribute sentinel",
            ])
            UIAccessibility.post(notification: .announcement, argument: text)
        case "swift":
            if let prepared {
                prepared.post()
                self.prepared = nil
            } else {
                AccessibilityNotification.Announcement("Swift notice").post()
            }
        case "delayed":
            state.text = "pending"
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(850)) { [weak self] in
                self?.post("Later signal")
                self?.state.text = "delayed"
            }
            return
        case "burst":
            post("First pulse")
            post("First pulse")
            post("Last pulse")
        case "bytes":
            // Exactly 512 bytes, a split four-byte scalar, and a full prefix.
            post(String(repeating: "é", count: 254) + "🌐")
            post(String(repeating: "v", count: 509) + "🌐tail")
            post(String(repeating: "j", count: 512) + "!")
        case "invalid":
            post("")
            post("Invalid\u{0}suffix")
        case "flood":
            for index in 1...72 { post("Sequence \(index)") }
        default:
            return
        }
        // Only the action name is exposed to accessibility tree readers.
        state.text = id
    }
}

@objc(CounterScene)
final class AnnouncementScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = AnnouncementScreen()
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class AnnouncementApp: UIResponder, UIApplicationDelegate {}
