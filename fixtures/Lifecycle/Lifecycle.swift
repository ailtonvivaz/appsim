import SwiftUI
import UIKit

// A SwiftUI subscriber and UIKit observers report independently. The actual
// SwiftUI environment phase is displayed separately from notification events.
private struct SwiftSubscriber: View {
    @Environment(\.scenePhase) private var phase
    let receive: (String) -> Void

    var body: some View {
        Text(String(describing: phase))
            .accessibilityIdentifier("swift-phase")
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in receive("R") }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in receive("B") }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in receive("F") }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in receive("A") }
    }
}

private final class Recorder: UIViewController {
    private var labels: [String: UILabel] = [:]
    private var armed = false
    private let names: [Notification.Name: String] = [
        UIApplication.willResignActiveNotification: "R",
        UIApplication.didEnterBackgroundNotification: "B",
        UIApplication.willEnterForegroundNotification: "F",
        UIApplication.didBecomeActiveNotification: "A",
        UIScene.willDeactivateNotification: "R",
        UIScene.didEnterBackgroundNotification: "B",
        UIScene.willEnterForegroundNotification: "F",
        UIScene.didActivateNotification: "A",
    ]

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let identifiers = ["app-events", "scene-events", "swift-events", "callbacks",
                           "callback-states", "app-callbacks", "recording", "fetch"]
        for (index, identifier) in identifiers.enumerated() {
            let label = UILabel(frame: CGRect(x: 24, y: 90 + index * 45, width: 345, height: 40))
            label.accessibilityIdentifier = identifier
            label.text = "None"
            view.addSubview(label)
            labels[identifier] = label
        }
        let button = UIButton(type: .system)
        button.accessibilityIdentifier = "start"
        button.setTitle("Record transitions", for: .normal)
        button.frame = CGRect(x: 24, y: 430, width: 305, height: 54)
        button.addTarget(self, action: #selector(start), for: .touchUpInside)
        view.addSubview(button)

        let child = UIHostingController(rootView: SwiftSubscriber { [weak self] event in
            self?.append("swift-events", event)
        })
        addChild(child)
        child.view.frame = CGRect(x: 24, y: 510, width: 320, height: 55)
        view.addSubview(child.view)
        child.didMove(toParent: self)
        for name in names.keys {
            NotificationCenter.default.addObserver(self, selector: #selector(observe(_:)), name: name, object: nil)
        }
    }

    @objc private func start() {
        for label in labels.values { label.text = "None" }
        labels["recording"]?.text = "Ready"
        armed = true
    }

    fileprivate func append(_ key: String, _ event: String) {
        guard armed, let label = labels[key], let text = label.text else { return }
        label.text = (text == "None" ? "" : text) + event
    }

    @objc private func observe(_ notification: Notification) {
        guard let event = names[notification.name] else { return }
        if let app = notification.object as? UIApplication, app === UIApplication.shared {
            append("app-events", event)
        } else if let scene = notification.object as? UIScene, scene === view.window?.windowScene {
            append("scene-events", event)
        }
    }

    func callback(_ event: String, _ scene: UIScene) {
        append("callbacks", event)
        let appValue = UIApplication.shared.applicationState.rawValue
        let sceneValue = scene.activationState.rawValue
        append("callback-states", "\(event)\(appValue)\(sceneValue)")
    }
}

@objc(LifecycleScene)
final class LifecycleScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let recorder = Recorder()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = recorder
        (UIApplication.shared.delegate as? LifecycleApp)?.recorder = recorder
        self.window = window
        window.makeKeyAndVisible()
    }
    func sceneWillResignActive(_ scene: UIScene) { recorder.callback("R", scene) }
    func sceneDidEnterBackground(_ scene: UIScene) { recorder.callback("B", scene) }
    func sceneWillEnterForeground(_ scene: UIScene) { recorder.callback("F", scene) }
    func sceneDidBecomeActive(_ scene: UIScene) { recorder.callback("A", scene) }
}

@main
final class LifecycleApp: UIResponder, UIApplicationDelegate {
    fileprivate weak var recorder: Recorder?

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completion: @escaping (UIBackgroundFetchResult) -> Void) {
        guard let aps = userInfo["aps"] as? [String: Int], aps == ["content-available": 1],
              application.applicationState == .background, Thread.isMainThread else {
            recorder?.append("fetch", "!")
            completion(.failed)
            return
        }
        switch userInfo["example"] as? String {
        case "double":
            recorder?.append("fetch", "D")
            completion(.newData)
            completion(.failed)
        case "delayed":
            recorder?.append("fetch", "A")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.75) { completion(.noData) }
        case "hold":
            recorder?.append("fetch", "H")
        case "old":
            recorder?.append("fetch", "O")
            completion(.noData)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { completion(.failed) }
        default:
            recorder?.append("fetch", "F")
            completion(.failed)
        }
    }

    // A scene delegate owns this app's lifecycle. Any extra callback here
    // would reveal duplicate delivery through both delegate APIs.
    func applicationWillResignActive(_ application: UIApplication) { recorder?.append("app-callbacks", "R") }
    func applicationDidEnterBackground(_ application: UIApplication) { recorder?.append("app-callbacks", "B") }
    func applicationWillEnterForeground(_ application: UIApplication) { recorder?.append("app-callbacks", "F") }
    func applicationDidBecomeActive(_ application: UIApplication) { recorder?.append("app-callbacks", "A") }
}
