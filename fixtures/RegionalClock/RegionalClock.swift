import UIKit

private func millis(_ seconds: TimeInterval) -> Int64 {
    Int64((seconds * 1000).rounded())
}

private final class ClockView: UIViewController {
    private let wall = UILabel()
    private let local = UILabel()
    private let system = UILabel()
    private var samples = 0
    private var clockChanges = 0
    private var zoneChanges = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        for (index, label) in [wall, local, system].enumerated() {
            label.frame = CGRect(x: 24, y: 100 + 85 * index, width: 345, height: 72)
            label.numberOfLines = 2
            label.accessibilityIdentifier = ["wall", "local", "system"][index]
            view.addSubview(label)
        }
        let refresh = UIButton(type: .system)
        refresh.accessibilityIdentifier = "refresh"
        refresh.setTitle("Read clock after 80 ms", for: .normal)
        refresh.frame = CGRect(x: 24, y: 400, width: 320, height: 54)
        refresh.addTarget(self, action: #selector(readAfterDelay), for: .touchUpInside)
        view.addSubview(refresh)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(clockChanged), name: UIApplication.significantTimeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(zoneChanged), name: .NSSystemTimeZoneDidChange, object: nil)
        sample()
    }

    @objc private func clockChanged() { clockChanges += 1 }
    @objc private func zoneChanged() { zoneChanges += 1 }

    @objc private func readAfterDelay() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
            self?.sample()
        }
    }

    private func display(_ label: UILabel, _ text: String, _ values: [String: Any]) {
        label.text = text
        let data = try! JSONSerialization.data(withJSONObject: values, options: .sortedKeys)
        label.accessibilityValue = String(decoding: data, as: UTF8.self)
    }

    private func sample() {
        samples += 1
        let date = Date()
        let now = Date.now
        let future = Date(timeIntervalSinceNow: 90)
        let zone = TimeZone.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let localDate = formatter.string(from: date)
        display(wall, localDate, [
            "swift_date": millis(date.timeIntervalSince1970),
            "swift_now": millis(now.timeIntervalSince1970),
            "swift_reference": millis(Date.timeIntervalSinceReferenceDate + Date.timeIntervalBetween1970AndReferenceDate),
            "swift_future": millis(future.timeIntervalSince1970),
            "swift_interval": millis(future.timeIntervalSinceNow),
        ])
        display(local, zone.identifier, [
            "local_date": localDate,
            "zone": zone.identifier,
            "calendar": Calendar.current.timeZone.identifier,
            "offset": zone.secondsFromGMT(for: date),
            "uptime": millis(ProcessInfo.processInfo.systemUptime),
            "samples": samples,
            "clock_changes": clockChanges,
            "zone_changes": zoneChanges,
        ])
        let probe = clockProbe()
        display(system, "Objective-C time in milliseconds\n\(probe["objc_date"]!)", probe)
    }
}

@objc(ClockScene)
final class ClockScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ClockView()
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class ClockApp: UIResponder, UIApplicationDelegate {}
