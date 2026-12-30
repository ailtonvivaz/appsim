import AppKit
import Darwin

final class Application: NSObject, NSApplicationDelegate {
    private let life: Lifetime
    private let session: Session
    private let phone: PhoneView
    private var window: NSWindow?
    private var timer: Timer?
    private var signals: [DispatchSourceSignal] = []
    private var closing = false
    private var exitCode: Int32 = 0

    init(_ endpoint: Endpoint) {
        life = endpoint.life
        session = Session(endpoint)
        phone = PhoneView(session: session)
    }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        let application = NSMenu()
        bar.addItem(withTitle: "appsim", action: nil, keyEquivalent: "").submenu = application
        application.addItem(withTitle: "Quit appsim", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = NSMenu(title: "File")
        bar.addItem(withTitle: "File", action: nil, keyEquivalent: "").submenu = file
        file.addItem(withTitle: "Save Screenshot…", action: #selector(PhoneView.saveScreenshot(_:)),
                     keyEquivalent: "s").target = phone
        file.addItem(phone.recordingItem)
        file.addItem(.separator())
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let display = NSMenu(title: "View")
        bar.addItem(withTitle: "View", action: nil, keyEquivalent: "").submenu = display
        display.addItem(withTitle: "Actual Size", action: #selector(PhoneView.actualSize(_:)), keyEquivalent: "0").target = phone
        display.addItem(phone.rotationItem)
        display.addItem(.separator())
        let frame = display.addItem(withTitle: "Show Device Frame", action: #selector(PhoneView.toggleFrame(_:)), keyEquivalent: "b")
        frame.target = phone
        frame.state = .on
        let indicators = display.addItem(withTitle: "Show Simulated Status Bar",
            action: #selector(PhoneView.toggleIndicators(_:)), keyEquivalent: "i")
        indicators.target = phone
        indicators.state = .on
        bar.addItem(withTitle: "Device", action: nil, keyEquivalent: "").submenu = phone.makeDeviceMenu()
        return bar
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 446, height: 948),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window = w
        w.isReleasedWhenClosed = false
        w.title = "appsim"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.minSize = CGSize(width: 290, height: 242)
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = phone
        phone.fitWindow()
        w.center()
        NSApp.mainMenu = menu()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(phone)
        NSApp.activate()
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            if self?.life.running == false { NSApp.terminate(nil) }
        }
        session.start(synchronizeStatus: phone.synchronizeStatus, present: phone.present,
                      status: phone.reconnecting) { [weak self] in
            guard let self, !self.closing else { return }
            self.exitCode = 4
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !closing {
            closing = true
            timer?.invalidate()
            // Closing control pipes and finalizing a movie are independent.
            // Keep servicing the main queue until both have finished.
            let pending = DispatchGroup()
            pending.enter()
            pending.enter()
            phone.cancelDeviceEditors()
            phone.finishRecording { pending.leave() }
            session.close { pending.leave() }
            pending.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if exitCode != 0 { exit(exitCode) }
    }
}

func runViewer() throws {
    let args = CommandLine.arguments
    guard args.count == 2 || (args.count == 3 && args[2] == "--check"),
          args[1].hasPrefix("/"), FileManager.default.isExecutableFile(atPath: args[1]) else {
        throw ViewerError.invalid
    }
    let life = Lifetime()
    let data = try Reader(STDIN_FILENO, life: life).line(until: now() + 8, limit: 4096)
    let grant = try Grant.parse(data)
    let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]), grant: grant, life: life)
    if args.count == 3 {
        try Session(endpoint).check()
        return
    }
    let app = NSApplication.shared
    let delegate = Application(endpoint)
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}

signal(SIGPIPE, SIG_IGN)
do {
    if Array(CommandLine.arguments.dropFirst()) == ["--self-test"] {
        do { try selfTest() }
        catch { throw ViewerError.check("self-test") }
    } else {
        try runViewer()
    }
} catch ViewerError.check(let phase) {
    fputs("Viewer failed during \(phase).\n", stderr)
    exit(4)
} catch {
    fputs("Viewer requires a valid engine and a private instance grant on stdin.\n", stderr)
    exit(2)
}
