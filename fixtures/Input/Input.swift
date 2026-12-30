import UIKit

// A controlled delay after the first contact lets the test distinguish a
// canceled touch from a late release. Only this view deliberately stalls.
private final class DelayedContact: UIView {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        accessibilityLabel = "began"
        Thread.sleep(forTimeInterval: 0.55)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        accessibilityLabel = "ended"
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        accessibilityLabel = touches.count > 1 ? "canceled \(touches.count)" : "canceled"
    }
}

// Only recognizers can update this result. Counting completed gestures also
// makes ticket replays visible if a request is accidentally dispatched twice.
private final class GesturePad: UIView {
    private var completed = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityIdentifier = "gestures"
        accessibilityLabel = "idle"
        backgroundColor = .systemTeal
        layer.cornerRadius = 12
        let double = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        for count in 2...5 {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.numberOfTouchesRequired = count
            addGestureRecognizer(tap)
        }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        addGestureRecognizer(pan)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        addGestureRecognizer(UIRotationGestureRecognizer(target: self, action: #selector(rotated(_:))))
    }

    required init?(coder: NSCoder) { return nil }

    private func record(_ name: String) {
        completed += 1
        accessibilityLabel = "\(name) \(completed)"
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        record(gesture.numberOfTapsRequired == 2 ? "double" : "tap-\(gesture.numberOfTouchesRequired)")
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended, gesture.translation(in: self).x > 60 else { return }
        record("pan")
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.state == .ended else { return }
        if gesture.scale > 1.5 { record("expand") }
        if gesture.scale < 0.65 { record("shrink") }
    }

    @objc private func rotated(_ gesture: UIRotationGestureRecognizer) {
        guard gesture.state == .ended, gesture.rotation > 0.45 else { return }
        record("rotate")
    }
}

// A real constraint follows UIKit's keyboard guide. Read the notifications
// independently so a stale guide cannot be hidden by a correctly drawn panel.
private final class KeyboardProbe: UIView {
    private var willBegin = CGRect.zero
    private var willEnd = CGRect.zero
    private var didEnd = CGRect.zero
    private var willCount = 0
    private var didCount = 0
    private var shows = 0
    private var hides = 0

    func install(in root: UIView) {
        isAccessibilityElement = true
        isUserInteractionEnabled = false
        accessibilityIdentifier = "keyboard-guide"
        accessibilityLabel = "Keyboard guide"
        backgroundColor = .systemBlue
        translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 350),
            widthAnchor.constraint(equalToConstant: 8),
            heightAnchor.constraint(equalToConstant: 8),
            bottomAnchor.constraint(equalTo: root.keyboardLayoutGuide.topAnchor)
        ])
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                     UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
    }

    @objc private func changed(_ note: Notification) {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        switch note.name {
        case UIResponder.keyboardWillChangeFrameNotification:
            willCount += 1
            willBegin = (note.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            willEnd = end.cgRectValue
        case UIResponder.keyboardDidChangeFrameNotification:
            didCount += 1
            didEnd = end.cgRectValue
        case UIResponder.keyboardWillShowNotification:
            shows += 1
        case UIResponder.keyboardWillHideNotification:
            hides += 1
        default: break
        }
    }

    override var accessibilityValue: String? {
        get {
            func values(_ rect: CGRect) -> [Int] {
                [rect.minX, rect.minY, rect.width, rect.height].map { Int($0.rounded()) }
            }
            let report = ["guide": values(superview?.keyboardLayoutGuide.layoutFrame ?? .zero),
                          "begin": values(willBegin), "will": values(willEnd), "did": values(didEnd),
                          "counts": [willCount, didCount, shows, hides]]
            guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        set { super.accessibilityValue = newValue }
    }
}

private final class InputScreen: UIViewController, UIScrollViewDelegate {
    private let plain = UITextField()
    private let secret = UITextField()
    private let email = UITextField()
    private let decimal = UITextField()
    private let mirror = UILabel()
    private let length = UILabel()
    private let motion = UILabel()
    private let scrolling = UILabel()
    private var swipes = 0
    private var holds = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        email.keyboardType = .emailAddress
        email.returnKeyType = .done
        email.addTarget(self, action: #selector(submit), for: .editingDidEndOnExit)
        decimal.keyboardType = .decimalPad
        for (field, name, x, y) in [(plain, "plain", 24, 86), (secret, "secret", 24, 144),
                                    (email, "email", 184, 86), (decimal, "decimal", 184, 144)] {
            field.accessibilityIdentifier = name
            field.frame = CGRect(x: x, y: y, width: 150, height: 46)
            field.borderStyle = .roundedRect
            field.isSecureTextEntry = field === secret
            field.placeholder = field === secret ? "Private input" : name.capitalized
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.spellCheckingType = .no
            field.smartDashesType = .no
            field.smartQuotesType = .no
            field.addTarget(self, action: #selector(edit(_:)), for: .editingChanged)
            view.addSubview(field)
        }
        for (label, name, y) in [(mirror, "mirror", 202), (length, "length", 234),
                                 (motion, "motion", 394), (scrolling, "scroll-state", 492)] {
            label.frame = CGRect(x: 24, y: y, width: 310, height: 30)
            label.accessibilityIdentifier = name
            label.font = .preferredFont(forTextStyle: .body)
            view.addSubview(label)
        }
        mirror.text = "empty"
        length.text = "0"
        scrolling.text = "top"
        updateMotion()

        let pad = UIView(frame: CGRect(x: 24, y: 280, width: 310, height: 104))
        pad.isAccessibilityElement = true
        pad.accessibilityIdentifier = "pad"
        pad.accessibilityLabel = "Swipe right or hold"
        pad.backgroundColor = .systemIndigo
        pad.layer.cornerRadius = 12
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.28
        pad.addGestureRecognizer(hold)
        pad.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(moved(_:))))
        view.addSubview(pad)

        let delayed = DelayedContact(frame: CGRect(x: 24, y: 432, width: 310, height: 50))
        delayed.isMultipleTouchEnabled = true
        delayed.isAccessibilityElement = true
        delayed.accessibilityIdentifier = "delayed"
        delayed.accessibilityLabel = "idle"
        delayed.backgroundColor = .systemOrange
        delayed.layer.cornerRadius = 12
        view.addSubview(delayed)

        let scroll = UIScrollView(frame: CGRect(x: 24, y: 530, width: 310, height: 190))
        scroll.isAccessibilityElement = true
        scroll.accessibilityIdentifier = "scroll"
        scroll.accessibilityLabel = "Scrollable content"
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentSize = CGSize(width: 310, height: 820)
        scroll.delegate = self
        for index in 0..<10 {
            let row = UILabel(frame: CGRect(x: 0, y: index * 82, width: 310, height: 74))
            row.text = "Row \(index + 1)"
            row.textAlignment = .center
            row.backgroundColor = .secondarySystemBackground
            scroll.addSubview(row)
        }
        view.addSubview(scroll)
        view.addSubview(GesturePad(frame: CGRect(x: 24, y: 728, width: 310, height: 102)))
        KeyboardProbe().install(in: view)
    }

    @objc private func edit(_ field: UITextField) {
        if field !== secret {
            mirror.text = field.text?.isEmpty == false ? field.text : "empty"
            if field === plain, field.text == "!" {
                secret.becomeFirstResponder()
            }
        } else {
            // The screen exposes only a count for the secure field.
            length.text = String(field.text?.count ?? 0)
        }
    }

    @objc private func submit() {
        mirror.text = "submitted"
    }

    private func updateMotion() {
        motion.text = "swipes \(swipes) holds \(holds)"
    }

    @objc private func moved(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended, gesture.translation(in: view).x > 80 else { return }
        swipes += 1
        updateMotion()
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .ended else { return }
        holds += 1
        updateMotion()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scrolling.text = scrollView.contentOffset.y > 50 ? "scrolled" : "top"
    }
}

@objc(CounterScene)
final class InputScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = InputScreen()
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class InputApp: UIResponder, UIApplicationDelegate {}
