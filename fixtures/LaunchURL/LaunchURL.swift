import CryptoKit
import Foundation

// Keep the original bytes and decoded parameter independently observable
// without echoing the URL. Every callback is recorded, including duplicates.
private struct Receipts {
    var events = [String]()
    var raw = "none"
    var value = "none"

    var sequence: String { events.isEmpty ? "idle" : events.joined(separator: " ") }

    private func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    mutating func record(_ url: URL, via source: String) {
        events.append(source)
        let process = ProcessInfo.processInfo
        if process.arguments.contains(where: { $0.contains(url.absoluteString) }) ||
            process.environment.values.contains(where: { $0.contains(url.absoluteString) }) {
            events.append("exposed")
        }
        raw = digest(url.absoluteString)
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let decoded = parts?.queryItems?.first { $0.name == "value" }?.value
        value = decoded.map(digest) ?? "missing"
    }
}

#if SWIFTUI
import SwiftUI

@main
struct LaunchApp: App {
    @State private var receipts = Receipts()

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text(receipts.sequence).accessibilityIdentifier("events")
                Text(receipts.raw).accessibilityIdentifier("raw")
                Text(receipts.value).accessibilityIdentifier("value")
            }
            .font(.system(.body, design: .monospaced))
            .padding()
            .onOpenURL { url in receipts.record(url, via: "swiftui") }
        }
    }
}
#else
import UIKit

private final class Screen: UIViewController {
    var receipts = Receipts() {
        didSet { if isViewLoaded { render() } }
    }
    private let events = UILabel()
    private let raw = UILabel()
    private let value = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        for (label, identifier) in [(events, "events"), (raw, "raw"), (value, "value")] {
            label.accessibilityIdentifier = identifier
            label.numberOfLines = 0
            label.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
            stack.addArrangedSubview(label)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor)
        ])
        render()
    }

    private func render() {
        events.text = receipts.sequence
        raw.text = receipts.raw
        value.text = receipts.value
    }
}

@main
final class LaunchApp: UIResponder, UIApplicationDelegate {
    // Share the journal so a scene launch that also calls the application
    // delegate with a URL is visible as two distinct deliveries.
    fileprivate static let screen = Screen()
    #if DELEGATE
    var window: UIWindow?
    #endif

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if let url = options?[.url] as? URL {
            Self.screen.receipts.record(url, via: "delegate")
        }
        #if DELEGATE
        let window = UIWindow(frame: UIScreen.main.bounds)
        self.window = window
        window.rootViewController = Self.screen
        window.makeKeyAndVisible()
        #endif
        return true
    }

    func application(_ app: UIApplication, open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        Self.screen.receipts.record(url, via: "delegate.open")
        return true
    }
}

#if SCENE
@objc(LaunchScene)
final class LaunchScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let screen = LaunchApp.screen
        let first = connectionOptions.urlContexts
        let second = connectionOptions.urlContexts
        if first.map(\.url.absoluteString).sorted() != second.map(\.url.absoluteString).sorted() {
            screen.receipts.events.append("unstable")
        }
        for context in first {
            screen.receipts.record(context.url, via: "scene")
        }
        let window = UIWindow(windowScene: scene)
        self.window = window
        window.rootViewController = screen
        window.makeKeyAndVisible()
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        for context in contexts {
            LaunchApp.screen.receipts.record(context.url, via: "scene.open")
        }
    }
}
#endif
#endif
