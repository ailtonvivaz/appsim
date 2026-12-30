import AppKit
import Darwin
import UniformTypeIdentifiers

private enum Failure: String, Error {
    case bootstrap, stream, selection, sheet, cancellation, validation, confirmation, export, shutdown
}

// PhoneView still configures, presents and completes the real save sheet.
// The factory pins the initial folder before AppKit starts presentation.
// The hidden check only cancels. The visible sheet requires a real click.
@MainActor
private final class PanelCheck: NSObject, NSOpenSavePanelDelegate {
    private let session: Session
    private let directory: URL
    private let manual: Bool
    private let window: NSWindow
    private lazy var phone = PhoneView(session: session) { [unowned self] in self.makePanel() }
    private let item = NSMenuItem(title: "Save Screenshot…", action: #selector(PhoneView.saveScreenshot(_:)),
                                  keyEquivalent: "s")
    private var active: NSSavePanel?
    private var display: DisplayedScreen?
    private var failed = false
    private var validated = false
    private var rejected = false

    init(_ endpoint: Endpoint, directory: URL, manual: Bool) {
        session = Session(endpoint)
        self.directory = directory
        self.manual = manual
        let origin = manual ? CGPoint.zero : CGPoint(x: -20000, y: -20000)
        let frame = NSRect(origin: origin, size: CGSize(width: 446, height: 948))
        window = NSWindow(contentRect: frame, styleMask: manual ? .titled : .borderless,
                          backing: .buffered, defer: false)
        super.init()
        item.target = phone
        window.isReleasedWhenClosed = false
        window.contentView = phone
        if manual {
            window.title = "appsim Screenshot Test"
            phone.fitWindow()
            window.center()
        } else {
            hide(window)
        }
    }

    private func hide(_ surface: NSWindow) {
        surface.alphaValue = 0
        surface.ignoresMouseEvents = true
        surface.animationBehavior = .none
        surface.isExcludedFromWindowsMenu = true
    }

    private func makePanel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.directoryURL = directory
        panel.isExtensionHidden = false
        panel.delegate = self
        if !manual { hide(panel) }
        active = panel
        return panel
    }

    private var destination: URL { directory.appendingPathComponent("Screenshot.png") }

    private func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    func panel(_ sender: Any, validate url: URL) throws {
        guard manual, let active, sender as? NSSavePanel === active, !validated,
              url.isFileURL, url.path == destination.path, (try? contents()) == [] else {
            rejected = true
            throw Failure.validation
        }
        validated = true
    }

    private func wait(_ reason: Failure, seconds: Double = 6, until ready: () -> Bool) async throws {
        fputs("panel: waiting for \(reason.rawValue)\n", stderr)
        let deadline = now() + seconds
        while true {
            if reason != .shutdown {
                if rejected { throw Failure.validation }
                if failed || display?.subscription.active == false { throw Failure.stream }
            }
            if ready() { return }
            guard now() < deadline else { throw reason }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
    }

    private func presentSheet() async throws -> NSSavePanel {
        fputs("panel: presenting native sheet\n", stderr)
        guard active == nil, window.attachedSheet == nil, try contents().isEmpty,
              phone.validateMenuItem(item), let action = item.action,
              NSApp.sendAction(action, to: phone, from: item), let panel = active,
              !phone.validateMenuItem(item) else { throw Failure.selection }
        try await wait(.sheet) {
            self.window.attachedSheet === panel && panel.sheetParent === self.window && panel.isVisible
                && panel.directoryURL?.path == self.directory.path
        }
        guard panel.nameFieldStringValue == destination.lastPathComponent,
              panel.allowedContentTypes == [.png], !panel.showsTagField,
              panel.delegate === self, try contents().isEmpty else { throw Failure.selection }
        return panel
    }

    func run() async throws {
        if manual { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
        guard window.isVisible, !phone.validateMenuItem(item) else { throw Failure.bootstrap }
        session.start(present: { [self] picture, screen in
            // Drain video without requiring a compositor on the hidden host.
            if display == screen { return .accepted }
            let result = phone.present(picture, screen)
            if result == .accepted { display = screen }
            return result
        }, status: { [self] message in
            phone.reconnecting(message)
            failed = true
        }, failed: { [self] in failed = true })
        try await wait(.stream, seconds: 10) { self.display != nil }
        guard !session.canDrive, display?.scale == 3, display?.canCapture == true else { throw Failure.stream }
        let panel = try await presentSheet()
        if !manual {
            guard !NSApp.isActive, window.alphaValue == 0, panel.alphaValue == 0,
                  window.ignoresMouseEvents, panel.ignoresMouseEvents else { throw Failure.sheet }
            panel.cancel(nil)
            try await wait(.cancellation) {
                self.window.attachedSheet == nil && self.phone.validateMenuItem(self.item)
            }
            guard !validated, try contents().isEmpty else { throw Failure.cancellation }
            return
        }

        // Never call endSheet with a synthetic response. The public ok:
        // action is unimplemented on some systems with remote save panels.
        try await wait(.confirmation, seconds: 45) { self.window.attachedSheet == nil }
        guard validated, panel.url?.path == destination.path else { throw Failure.confirmation }
        try await wait(.export, seconds: 10) { self.phone.validateMenuItem(self.item) }
        guard try contents() == [destination.lastPathComponent] else { throw Failure.export }
    }

    func close() async throws {
        if let active, window.attachedSheet === active { active.cancel(nil) }
        window.orderOut(nil)
        var done = false
        session.close { done = true }
        try await wait(.shutdown, seconds: 4) { done }
        window.close()
    }
}

@main
private enum LivePanel {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        guard getpgrp() == getpid() || setpgid(0, 0) == 0 else {
            fputs("panel: could not isolate the process group\n", stderr)
            exit(2)
        }
        do {
            let args = CommandLine.arguments
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            fputs("panel: checking input\n", stderr)
            guard args.count == 3, args[1].hasPrefix("/"), ["--cancel", "--confirm"].contains(args[2]),
                  root.lastPathComponent.hasPrefix("appsim-panel-") else { throw Failure.bootstrap }
            let manual = args[2] == "--confirm"
            fputs("panel: reading the grant\n", stderr)
            let life = Lifetime()
            let line = try Reader(STDIN_FILENO, life: life).line(until: now() + 6, limit: 4096)
            let endpoint = Endpoint(executable: URL(fileURLWithPath: args[1]), grant: try Grant.parse(line), life: life)
            let directory = root.appendingPathComponent("output", isDirectory: true)
            fputs("panel: preparing the temporary directory\n", stderr)
            guard mkdir(directory.path, 0o700) == 0 else { throw Failure.bootstrap }
            let app = NSApplication.shared
            fputs("panel: configuring host window\n", stderr)
            let policy: NSApplication.ActivationPolicy = manual ? .regular : .accessory
            guard app.activationPolicy() == policy || app.setActivationPolicy(policy) else { throw Failure.bootstrap }
            Task { @MainActor in
                let check = PanelCheck(endpoint, directory: directory, manual: manual)
                do {
                    do { try await check.run() }
                    catch { try? await check.close(); throw error }
                    try await check.close()
                    print(manual ? "Native save panel confirmed" : "Native save panel canceled")
                    exit(0)
                } catch {
                    let reason = (error as? Failure)?.rawValue ?? "unknown"
                    fputs("panel: failed during \(reason)\n", stderr)
                    exit(3)
                }
            }
            app.run()
            exit(3)
        } catch {
            exit(2)
        }
    }
}
