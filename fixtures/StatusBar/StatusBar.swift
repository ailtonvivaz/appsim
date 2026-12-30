import UIKit

private final class Measurement: UILabel {
    var read: (() -> String?)?

    override var accessibilityValue: String? {
        get { read?() }
        set { super.accessibilityValue = newValue }
    }
}

private final class Overlay: UIViewController {
    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { .darkContent }
}

// Only style is delegated to this child. Its visibility preference must
// never override the screen's independent decision.
private final class StatusRegion: UIViewController {
    private let choices: [(String, UIStatusBarStyle)] = [
        ("automatic", .default), ("light", .lightContent), ("dark", .darkContent)
    ]
    private var index = 0
    private var measuring = false
    var requested: String { choices[index].0 }
    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        // Reading the manager here must not start another preference walk.
        if !measuring {
            measuring = true
            _ = viewIfLoaded?.window?.windowScene?.statusBarManager?.statusBarFrame
            measuring = false
        }
        return choices[index].1
    }

    func advance() {
        index = (index + 1) % choices.count
        setNeedsStatusBarAppearanceUpdate()
    }
}

private final class FullScreen: UIViewController {
    override var preferredStatusBarStyle: UIStatusBarStyle { .darkContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .green
        let close = UIButton(type: .system)
        close.setTitle("Return", for: .normal)
        close.accessibilityIdentifier = "dismiss"
        close.addTarget(self, action: #selector(closePage), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(close)
        NSLayoutConstraint.activate([
            close.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            close.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    @objc private func closePage() {
        dismiss(animated: false)
    }
}

private final class Screen: UIViewController {
    private var requestedHidden = false
    private var overlay: UIWindow?
    private let region = StatusRegion()
    override var childForStatusBarStyle: UIViewController? { region }
    override var prefersStatusBarHidden: Bool { requestedHidden }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        // A uniform strip lets a client detect decoration added to a capture.
        addChild(region)
        let strip = region.view!
        strip.backgroundColor = UIColor(red: 0, green: 1, blue: 0, alpha: 1)
        strip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        region.didMove(toParent: self)

        let measurement = Measurement()
        measurement.text = "Status bar"
        measurement.textAlignment = .center
        measurement.accessibilityIdentifier = "measurement"
        measurement.read = { [weak self] in self?.report() }
        let visibility = UIButton(type: .system)
        visibility.setTitle("Toggle status bar", for: .normal)
        visibility.accessibilityIdentifier = "visibility"
        visibility.addTarget(self, action: #selector(changeVisibility), for: .touchUpInside)
        let cover = UIButton(type: .system)
        cover.setTitle("Toggle overlay", for: .normal)
        cover.accessibilityIdentifier = "overlay"
        cover.addTarget(self, action: #selector(changeOverlay), for: .touchUpInside)
        let style = UIButton(type: .system)
        style.setTitle("Change symbol color", for: .normal)
        style.accessibilityIdentifier = "style"
        style.addTarget(self, action: #selector(changeStyle), for: .touchUpInside)
        let present = UIButton(type: .system)
        present.setTitle("Open full screen", for: .normal)
        present.accessibilityIdentifier = "present"
        present.addTarget(self, action: #selector(showPage), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [measurement, visibility, cover, style, present])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: view.topAnchor),
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: 80),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    @objc private func changeVisibility() {
        requestedHidden.toggle()
        setNeedsStatusBarAppearanceUpdate()
    }

    @objc private func changeStyle() {
        region.advance()
    }

    @objc private func showPage() {
        let page = FullScreen()
        page.modalPresentationStyle = .fullScreen
        present(page, animated: false)
    }

    @objc private func changeOverlay() {
        if let overlay {
            overlay.isHidden = true
            self.overlay = nil
        } else if let scene = view.window?.windowScene {
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            window.backgroundColor = .clear
            window.rootViewController = Overlay()
            window.rootViewController?.view.backgroundColor = .clear
            window.isUserInteractionEnabled = false
            window.accessibilityElementsHidden = true
            window.isHidden = false
            overlay = window
        }
    }

    // Read UIKit directly on every accessibility query, including when the
    // manager is absent. Never infer its values from the safe-area insets.
    private func report() -> String? {
        guard let window = view.window, let scene = window.windowScene else { return nil }
        let insets = window.safeAreaInsets
        var result: [String: Any] = [
            "safeArea": [insets.top, insets.left, insets.bottom, insets.right],
            "key": window.isKeyWindow,
            "requestedHidden": requestedHidden,
            "requestedStyle": region.requested,
            "delegated": parent?.childForStatusBarHidden === self,
            "delegatedStyle": parent?.childForStatusBarStyle === self && childForStatusBarStyle === region,
            "overlay": overlay?.isHidden == false,
            "managerClass": NSNull(), "frame": NSNull(), "hidden": NSNull()
        ]
        if let manager = scene.statusBarManager {
            let implementation: AnyClass = object_getClass(manager) ?? UIStatusBarManager.self
            let frame = manager.statusBarFrame
            result["managerClass"] = NSStringFromClass(implementation)
            result["frame"] = [frame.origin.x, frame.origin.y, frame.width, frame.height]
            result["hidden"] = manager.isStatusBarHidden
            if let method = class_getInstanceMethod(implementation, #selector(getter: UIStatusBarManager.statusBarFrame)),
               let encoding = method_getTypeEncoding(method) {
                result["frameEncoding"] = String(cString: encoding)
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class Container: UIViewController {
    private let screen = Screen()
    override var childForStatusBarHidden: UIViewController? { screen }
    override var childForStatusBarStyle: UIViewController? { screen }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(screen)
        screen.view.frame = view.bounds
        screen.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(screen.view)
        screen.didMove(toParent: self)
    }
}

@objc(CounterScene)
final class StatusBarScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = Container()
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class StatusBarApp: UIResponder, UIApplicationDelegate {}
