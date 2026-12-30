import AppKit

enum InstanceToolResult {
    case value(JSON)
    case dispatched, rejected, uncertain, unavailable, noFocus, screenChanged
}

struct InstanceToolRequest {
    let name: String
    let args: JSON
    let mutates: Bool
    var requiresDriver: Bool { mutates || name == "clipboard" || name == "console" || name == "announcements" }
    var editsField: Bool { name == "fill" }

    private init(_ name: String, reading args: JSON = [:]) {
        self.name = name
        self.args = args
        mutates = false
    }

    private init(_ name: String, writing args: JSON) {
        self.name = name
        self.args = args
        mutates = true
    }

    func allowed(_ commands: Set<String>, canDrive: Bool) -> Bool {
        guard commands.contains(name), canDrive || !requiresDriver else { return false }
        if name == "camera_source" || name == "camera" {
            return commands.isSuperset(of: ["camera", "camera_source"])
        }
        return true
    }

    static let clipboard = Self("clipboard")
    static let clear = Self("set_clipboard", writing: ["text": ""])
    static let clearField = Self("fill", writing: ["text": ""])
    static let traffic = Self("traffic")
    static let camera = Self("camera")

    static func console(after: UInt64 = 0) -> Self {
        Self("console", reading: after == 0 ? [:] : ["after": after])
    }

    static func supportsAnnouncements(_ hello: JSON) -> Bool {
        boolean(hello["can_drive"]) == true && boolean(hello["capture_announcements"]) == true &&
            (hello["commands"] as? [String])?.contains("announcements") == true &&
            (hello["fidelity"] as? JSON)?["announcements"] as? String == "partial"
    }

    static func announcements(after: UInt64 = 0, limit: Int = AnnouncementPage.maximum) -> Self? {
        guard (1...AnnouncementPage.maximum).contains(limit) else { return nil }
        var args: JSON = ["limit": limit]
        if after != 0 { args["after"] = after }
        return Self("announcements", reading: args)
    }

    static func setClipboard(_ text: String) -> Self? {
        guard !text.isEmpty, validClipboard(text) else { return nil }
        return Self("set_clipboard", writing: ["text": text])
    }

    static func validClipboard(_ text: String) -> Bool {
        text.utf8.count <= InstanceTool.clipboard.limit && !text.utf8.contains(0)
    }

    static func supportsFill(_ hello: JSON) -> Bool {
        boolean(hello["can_drive"]) == true && (hello["commands"] as? [String])?.contains("fill") == true
    }

    static func replaceText(_ text: String) -> Self? {
        // Clearing is a separate, explicit action. Preserve LF and joiners.
        guard !text.isEmpty, text.utf8.count <= InstanceTool.text.limit,
              text.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 0...9, 11...31, 127...159, 0x2028, 0x2029: return false
                  default: return true
                  }
              }) else { return nil }
        return Self("fill", writing: ["text": text])
    }

    // Bind the draft to the displayed revision, never a newer one learned
    // while the sheet was open. Other tools keep their original wire format.
    func mutationArgs(on displayed: Geometry, current: Geometry) -> JSON? {
        guard mutates, current.hasSameCoordinates(as: displayed) else { return nil }
        guard editsField else { return args }
        guard let text = args["text"] as? String else { return nil }
        return ["text": text, "revision": displayed.revision]
    }

    static func open(_ text: String) -> Self? {
        // The engine separately verifies that the app declares this scheme.
        guard text.utf8.count <= InstanceTool.link.limit,
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let url = URL(string: text, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), url.user == nil, url.password == nil,
              !["file", "http", "https", "ftp", "data", "javascript", "mailto", "tel",
                "sms", "facetime", "itms-apps", "app-settings"].contains(scheme)
        else { return nil }
        return Self("open", writing: ["url": text])
    }

    static func source(_ source: Int, qr: String) -> Self? {
        guard (1...2).contains(source), qr.utf8.count <= InstanceTool.camera.limit,
              !qr.utf8.contains(0) else { return nil }
        var args: JSON = ["source": source]
        // Omitting the field clears a prior code. An empty field is invalid.
        if !qr.isEmpty { args["qr"] = qr }
        return Self("camera_source", writing: args)
    }
}

enum InstanceTool: String, CaseIterable {
    case clipboard = "Clipboard"
    case text = "Text"
    case link = "Deep Link"
    case network = "Network"
    case camera = "Camera"
    case console = "Console"
    case announcements = "Announcements"

    static func visible(_ commands: Set<String>, canDrive: Bool) -> [Self] {
        allCases.filter {
            switch $0 {
            case .clipboard: return canDrive && !commands.isDisjoint(with: ["set_clipboard", "clipboard"])
            case .text: return InstanceToolRequest.clearField.allowed(commands, canDrive: canDrive)
            case .link: return canDrive && commands.contains("open")
            case .network: return commands.contains("traffic")
            case .camera: return InstanceToolRequest.camera.allowed(commands, canDrive: canDrive)
            case .console: return InstanceToolRequest.console().allowed(commands, canDrive: canDrive)
            case .announcements: return InstanceToolRequest.announcements()?.allowed(commands, canDrive: canDrive) == true
            }
        }
    }

    var read: InstanceToolRequest? {
        switch self {
        case .clipboard: return .clipboard
        case .text, .link: return nil
        case .network: return .traffic
        case .camera: return .camera
        case .console: return .console()
        case .announcements: return .announcements()
        }
    }

    var limit: Int {
        switch self {
        case .clipboard: return 8192
        case .text: return 512
        case .link: return 2048
        case .network, .console, .announcements: return 0
        case .camera: return 256
        }
    }
}

private func toolCount(_ value: Any?) -> UInt64? {
    guard let n = number(value) else { return nil }
    return UInt64(n.stringValue)
}

// Both opt-in captures assign contiguous IDs and evict only a prefix.
// Project individual entries immediately. Never keep the peer's dictionary.
private struct CapturePage {
    let lines: [String]
    let evicted: UInt64
    let newer: UInt64?

    init?(_ reply: JSON, after: UInt64, limit: Int, capacity: UInt64,
          project: (JSON, UInt64, UInt64) -> String?) {
        guard let entries = reply["entries"] as? [Any], entries.count <= limit,
              boolean(reply["partial"]) == true, let sequence = toolCount(reply["sequence"]), sequence > 0,
              let oldest = toolCount(reply["oldest"]), let next = toolCount(reply["next"]),
              let more = boolean(reply["more"]), !more || entries.count == limit,
              let overwritten = toolCount(reply["overwritten"]), let expired = toolCount(reply["expired"]),
              overwritten <= UInt64.max - expired else { return nil }
        evicted = overwritten + expired
        guard oldest == 0 || oldest - 1 == evicted else { return nil }
        newer = more ? next : nil
        if entries.isEmpty {
            guard next == after, oldest <= after else { return nil }
            lines = []
            return
        }
        var rows: [String] = []
        var cursor = max(after, evicted)
        var previous: UInt64 = 0
        var first: UInt64 = 0
        for item in entries {
            guard let entry = item as? JSON, let id = toolCount(entry["id"]),
                  cursor < UInt64.max, id == cursor + 1,
                  let elapsed = toolCount(entry["elapsed_ms"]), elapsed >= previous else { return nil }
            if rows.isEmpty { first = elapsed }
            guard elapsed - first < 60_000, let line = project(entry, id, elapsed) else { return nil }
            rows.append(line)
            cursor = id
            previous = elapsed
        }
        guard oldest > 0, next == cursor, cursor - evicted <= capacity,
              !more || (cursor < UInt64.max && cursor - evicted < capacity) else { return nil }
        lines = rows
    }
}

struct InstanceConsolePage {
    private static let levels = ["debug", "info", "warning", "error", "fault"]
    private static let codes = ["ready", "action", "warning", "failure", "sample"]
    let lines: [String]
    let minimum: String
    let evicted: UInt64
    let newer: UInt64?

    init?(_ reply: JSON, after: UInt64) {
        guard let level = reply["level"] as? String, let threshold = Self.levels.firstIndex(of: level)
        else { return nil }
        let page = CapturePage(reply, after: after, limit: 64, capacity: 256) { entry, _, elapsed in
            guard let source = entry["source"] as? String, source == "stdout" || source == "stderr",
                  let raw = entry["level"] as? String, let rank = Self.levels.firstIndex(of: raw), rank >= threshold,
                  let inferred = boolean(entry["inferred"]), let truncated = boolean(entry["truncated"]),
                  let event = entry["event"] as? String,
                  !inferred || raw == (source == "stdout" ? "info" : "error"),
                  !(inferred || truncated) || event == "redacted" else { return nil }
            let label = Self.levels[rank].uppercased().padding(toLength: 9, withPad: " ", startingAt: 0)
            let stream = source == "stdout" ? "stdout" : "stderr"
            let code = Self.codes.first(where: { $0 == event }) ?? "hidden"
            let flags = (inferred ? " · inferred" : "") + (truncated ? " · truncated" : "")
            return "\(label)\(stream)  \(code)  +\(elapsed) ms\(flags)"
        }
        guard let page else { return nil }
        lines = page.lines.reversed()
        minimum = Self.levels[threshold]
        evicted = page.evicted
        newer = page.newer
    }
}

struct AnnouncementPage: CustomStringConvertible, CustomDebugStringConvertible {
    static let maximum = 16
    let lines: [String]
    let evicted: UInt64
    let newer: UInt64?
    var description: String { "AnnouncementPage(\(lines.count) posts)" }
    var debugDescription: String { description }

    init?(_ reply: JSON, after: UInt64, limit: Int) {
        guard (1...Self.maximum).contains(limit) else { return nil }
        let page = CapturePage(reply, after: after, limit: limit, capacity: 64) { entry, id, elapsed in
            guard let text = entry["text"] as? String, !text.isEmpty, text.utf8.count <= 512,
                  !text.utf8.contains(0), let truncated = boolean(entry["truncated"]) else { return nil }
            let flag = truncated ? " · Truncated" : ""
            return "Post \(id) · +\(elapsed) ms\(flag)\n\u{2068}\(Self.displayText(text))\u{2069}"
        }
        guard let page else { return nil }
        lines = page.lines
        evicted = page.evicted
        newer = page.newer
    }

    // Keep app text inside a directional isolate, separate from metadata.
    // Escape line breaks, controls and bidi overrides without splitting
    // emoji joiners, combining marks or natural right-to-left writing.
    private static func displayText(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 92: result += "\\\\"
            case 9: result += "\\t"
            case 10: result += "\\n"
            case 13: result += "\\r"
            case 0...31, 127...159, 0x61C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x206F:
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

// Ignore extra fields, including any payload or diagnostic supplied by a peer.
enum InstanceToolReport {
    case clipboard(String)
    case network([(String, UInt64)])
    case camera(Int, String)
    case console(InstanceConsolePage)
    case announcements(AnnouncementPage)
    case unavailable

    init?(_ tool: InstanceTool, _ reply: JSON, after: UInt64 = 0, limit: Int = AnnouncementPage.maximum) {
        func count(_ key: String) -> UInt64? { toolCount(reply[key]) }
        switch tool {
        case .console:
            guard let page = InstanceConsolePage(reply, after: after) else { return nil }
            self = .console(page)
        case .announcements:
            guard let page = AnnouncementPage(reply, after: after, limit: limit) else { return nil }
            self = .announcements(page)
        case .clipboard:
            guard let text = reply["text"] as? String, InstanceToolRequest.validClipboard(text) else { return nil }
            self = .clipboard(text)
        case .text, .link:
            return nil
        case .network:
            guard boolean(reply["partial"]) == true, let available = boolean(reply["available"]) else { return nil }
            guard available else { self = .unavailable; return }
            guard let started = count("started"), let completed = count("completed"),
                  let active = count("in_flight"), let failed = count("failed"),
                  let http = count("http_responses"), let errors = count("http_errors"),
                  let sent = count("bytes_sent"), let received = count("bytes_received"),
                  let duration = count("duration_ms"),
                  started >= completed, started - completed == active,
                  failed <= completed, http <= completed, errors <= http else { return nil }
            self = .network([("Started", started), ("In flight", active), ("Completed", completed),
                             ("Failed or canceled", failed), ("HTTP responses", http),
                             ("HTTP errors", errors), ("Sent (bytes)", sent),
                             ("Received (bytes)", received), ("Total duration (ms)", duration)])
        case .camera:
            guard boolean(reply["available"]) == true,
                  let source = count("source"), (1...2).contains(source),
                  let qr = boolean(reply["qr_enabled"]), let running = boolean(reply["running"]),
                  let interrupted = boolean(reply["interrupted"]),
                  let authorized = boolean(reply["authorized"]),
                  let position = reply["position"] as? String, ["front", "back", "none"].contains(position),
                  count("frames") != nil, let photos = count("photos"), let scans = count("scans") else { return nil }
            let state = [source == 1 ? "Blue" : "Red", position == "none" ? "No lens" : position.capitalized,
                         running ? "Running" : "Stopped", authorized ? "Allowed" : "No access"]
            let first = state.joined(separator: " · ") + (interrupted ? " · Interrupted" : "")
            let code = qr ? "QR on" : "QR off"
            self = .camera(Int(source), first + "\n\(code) · Scans \(scans.formatted())\nPhotos \(photos.formatted())")
        }
    }
}

// A canceled sheet and a newly opened one can have identical capabilities.
// Never accept a late reply just because the command still looks valid.
struct InstanceToolGate {
    private var current: UUID?
    var busy: Bool { current != nil }

    mutating func start() -> UUID? {
        guard !busy else { return nil }
        let id = UUID()
        current = id
        return id
    }

    mutating func finish(_ id: UUID) -> Bool {
        guard current == id else { return false }
        current = nil
        return true
    }

    mutating func cancel() { current = nil }
}

// The disclosure holds only a deadline. No timer retains a page or draft.
struct ToolDisclosure {
    private let deadline: ContinuousClock.Instant

    init?(_ tool: InstanceTool, from start: ContinuousClock.Instant = .now) {
        switch tool {
        case .announcements: deadline = start + .seconds(15)
        case .clipboard: deadline = start + .seconds(20)
        default: return nil
        }
    }

    func visible(authorized: Bool, at instant: ContinuousClock.Instant = .now) -> Bool {
        authorized && instant < deadline
    }
}

// Keep drafts out of the field editor shared by other controls, system
// services, undo history and desktop paste commands.
@MainActor
private final class ToolEditor: NSTextView {
    override func copy(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
    override func paste(_ sender: Any?) {}
    override func pasteAsPlainText(_ sender: Any?) {}
    override func pasteAsRichText(_ sender: Any?) {}
    override func performFindPanelAction(_ sender: Any?) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }
    override func dragSelection(with event: NSEvent, offset: NSSize, slideBack: Bool) -> Bool { false }
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? { nil }
    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(self) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(self) }

    func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = false
        usesFontPanel = false
        usesFindPanel = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        if #available(macOS 15.0, *) { writingToolsBehavior = .none }
        unregisterDraggedTypes()
        font = .systemFont(ofSize: NSFont.systemFontSize)
        textContainerInset = NSSize(width: 4, height: 6)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
    }
}

private final class ToolForm: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class InstanceTools: NSObject, NSTextViewDelegate {
    private var panel: NSPanel?
    private var commands: Set<String> = []
    private var canDrive = false
    private var perform: ((InstanceToolRequest, @escaping (InstanceToolResult) -> Void) -> Void)?
    private var gate = InstanceToolGate()
    private var protectedAccess: (() -> Bool)?
    private var reveal: ToolDisclosure?
    private var revealTimer: Timer?
    private var draftTimer: Timer?
    private var sections: [InstanceTool] = []
    private var tool: InstanceTool = .clipboard
    private let editor = ToolEditor()
    private let scroll = NSScrollView()
    private let selector = NSPopUpButton(frame: .zero, pullsDown: false)
    private let sources = NSSegmentedControl(labels: ["Blue", "Red"], trackingMode: .selectOne,
                                             target: nil, action: nil)
    private let descriptionText = NSTextField(wrappingLabelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let read = NSButton()
    private let send = NSButton()
    private let clear = NSButton()
    private let metrics = NSView()
    private let nextPage = NSButton()
    private let hide = NSButton()
    private var nextCursor: UInt64?

    var isPresented: Bool { panel != nil }

    nonisolated static func available(commands: Set<String>, canDrive: Bool) -> Bool {
        !InstanceTool.visible(commands, canDrive: canDrive).isEmpty
    }

    func present(for window: NSWindow?, commands: Set<String>, canDrive: Bool,
                 protectedAccess: @escaping () -> Bool,
                 perform: @escaping (InstanceToolRequest, @escaping (InstanceToolResult) -> Void) -> Void) {
        guard let window, panel == nil, window.attachedSheet == nil else { return }
        sections = InstanceTool.visible(commands, canDrive: canDrive)
        guard !sections.isEmpty else { return }
        self.commands = commands
        self.canDrive = canDrive
        self.protectedAccess = protectedAccess
        self.perform = perform
        let form = ToolForm(frame: NSRect(x: 0, y: 0, width: 420, height: 356))
        let sheet = NSPanel(contentRect: form.bounds, styleMask: .titled, backing: .buffered, defer: false)
        panel = sheet
        sheet.isReleasedWhenClosed = false
        sheet.isRestorable = false
        sheet.title = "Instance Tools"
        sheet.appearance = window.appearance
        sheet.contentView = form
        configure(form)
        selectTool()
        NotificationCenter.default.addObserver(self, selector: #selector(resigningActive(_:)),
                                               name: NSApplication.willResignActiveNotification, object: nil)
        window.beginSheet(sheet) { [weak self, weak sheet] _ in
            guard let self, self.panel === sheet else { return }
            self.reset()
        }
    }

    @objc func cancel() {
        guard let sheet = panel else { return }
        reset()
        sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
    }

    private func reset() {
        NotificationCenter.default.removeObserver(self, name: NSApplication.willResignActiveNotification, object: nil)
        gate.cancel()
        forget()
        editor.delegate = nil
        protectedAccess = nil
        perform = nil
        panel = nil
        commands = []
        canDrive = false
    }

    @objc private func resigningActive(_ notification: Notification) {
        guard tool == .announcements || reveal != nil else { return }
        // Including a pending read prevents its late reply revealing text
        // after the user has switched to another application.
        gate.cancel()
        forget()
        message("")
        update()
    }

    private func configure(_ form: NSView) {
        func add(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            view.frame = NSRect(x: x, y: y, width: width, height: height)
            form.addSubview(view)
        }
        selector.removeAllItems()
        selector.addItems(withTitles: sections.map(\.rawValue))
        selector.selectItem(at: 0)
        selector.target = self
        selector.action = #selector(changeTool)
        selector.setAccessibilityLabel("Choose an instance tool")
        add(selector, 18, 16, 384, 28)
        add(descriptionText, 20, 54, 380, 36)
        sources.setAccessibilityLabel("Synthetic camera graphic")
        sources.target = self
        sources.action = #selector(changeSource)
        add(sources, 18, 92, 384, 28)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        add(scroll, 20, 94, 380, 128)
        editor.frame = NSRect(origin: .zero, size: scroll.contentSize)
        editor.configure()
        editor.delegate = self
        scroll.documentView = editor
        add(counter, 20, 228, 380, 18)
        add(summary, 20, 162, 380, 62)
        add(metrics, 20, 92, 380, 164)
        add(read, 14, 263, 104, 32)
        add(nextPage, 118, 263, 112, 32)
        add(clear, 118, 263, 98, 32)
        add(send, 257, 263, 149, 32)
        add(hide, 302, 263, 104, 32)
        let done = NSButton(title: "Done", target: self, action: #selector(cancel))
        done.keyEquivalent = "\u{1b}"
        for (button, action) in [(read, #selector(readOrHide)), (nextPage, #selector(readNewer)),
                                 (clear, #selector(clearTarget)), (hide, #selector(hideDisclosure)),
                                 (send, #selector(submit))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        nextPage.title = "Next Page"
        hide.title = "Hide"
        hide.setAccessibilityLabel("Hide observed accessibility posts")
        let divider = NSBox()
        divider.boxType = .separator
        add(divider, 20, 300, 380, 1)
        add(status, 20, 312, 292, 38)
        add(done, 319, 311, 87, 32)
        for label in [descriptionText, counter, status] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
        }
        summary.font = .systemFont(ofSize: 12)
        summary.alignment = .center
        summary.textColor = .secondaryLabelColor
    }

    @objc private func changeTool() {
        guard sections.indices.contains(selector.indexOfSelectedItem), !gate.busy,
              tool != sections[selector.indexOfSelectedItem] else { return }
        selectTool()
    }

    private func selectTool() {
        forget()
        tool = sections[selector.indexOfSelectedItem]
        let editingCamera = tool == .camera && canDrive
        let reportOnly = tool == .network || tool == .console
        sources.isHidden = !editingCamera
        summary.isHidden = !reportOnly && tool != .camera
        summary.frame.origin.y = editingCamera ? 196 : 162
        metrics.isHidden = !reportOnly
        let writable = canDrive && tool != .announcements && (tool != .clipboard || commands.contains("set_clipboard"))
        send.isHidden = reportOnly || !writable
        clear.isHidden = (tool != .clipboard && tool != .text) || !writable
        read.isHidden = tool.read?.allowed(commands, canDrive: canDrive) != true
        scroll.isHidden = reportOnly || (tool == .camera && !canDrive)
        let height: CGFloat = tool == .announcements ? 162 : 128
        scroll.frame = NSRect(x: 20, y: editingCamera ? 124 : 94, width: 380, height: editingCamera ? 44 : height)
        editor.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        editor.setFrameSize(scroll.contentSize)
        counter.frame.origin.y = editingCamera ? 173 : 228
        switch tool {
        case .clipboard:
            if read.isHidden {
                descriptionText.stringValue = "Type text for this instance. The Mac clipboard stays separate."
            } else if writable {
                descriptionText.stringValue = "Type text for this instance. Read shows its clipboard for 20 seconds. The Mac clipboard stays separate."
            } else {
                descriptionText.stringValue = "Read shows this instance’s clipboard for 20 seconds."
            }
            editor.setAccessibilityLabel("Instance clipboard text")
            send.title = "Set Clipboard"
            clear.title = "Clear"
            clear.setAccessibilityLabel("Clear instance clipboard")
        case .text:
            descriptionText.stringValue = "Replace all text in the app’s focused field. Only multiline text views accept line breaks."
            editor.setAccessibilityLabel("Replacement text for the app’s focused field")
            send.title = "Replace Text"
            clear.title = "Clear Field"
            clear.setAccessibilityLabel("Clear the app’s focused text field")
        case .link:
            descriptionText.stringValue = "Type an encoded URL with a custom scheme declared by this app. Only this instance receives the link."
            editor.setAccessibilityLabel("Custom app URL")
            send.title = "Send Link"
        case .network:
            descriptionText.stringValue = "Partial totals for observed URLSession data tasks. Bytes and duration cover completed tasks."
            summary.stringValue = "Choose Refresh to read the current totals."
        case .console:
            descriptionText.stringValue = "Partial stdout and stderr capture. Unknown codes are hidden. Each page shows its newest events first."
            summary.stringValue = "Choose Refresh to read up to 64 retained events."
            nextPage.setAccessibilityLabel("Read newer console events")
        case .announcements:
            descriptionText.stringValue = "Partial list of accessibility posts observed from the app. Each page hides after 15 seconds."
            editor.setAccessibilityLabel("Observed accessibility posts, oldest first")
            nextPage.setAccessibilityLabel("Read newer accessibility posts")
        case .camera:
            descriptionText.stringValue = editingCamera
                ? "Synthetic graphics only. Manage access in Simulated Permissions. Apply without QR text to remove the code."
                : "View synthetic camera activity. A driver can change the graphic and manage the app’s simulated permission."
            summary.stringValue = "Choose Refresh to read the camera status."
            editor.setAccessibilityLabel("Optional QR test text")
            send.title = "Apply Graphic"
        }
        message("")
        update()
        if editor.isEditable { panel?.makeFirstResponder(editor) }
        else { panel?.makeFirstResponder(read) }
    }

    private func forget() {
        revealTimer?.invalidate()
        revealTimer = nil
        reveal = nil
        nextCursor = nil
        sources.selectedSegment = -1
        editor.unmarkText()
        editor.string = ""
        draftTimer?.invalidate()
        draftTimer = nil
        editor.scrollToBeginningOfDocument(nil)
        summary.stringValue = ""
        metrics.subviews.forEach { $0.removeFromSuperview() }
    }

    private var draft: InstanceToolRequest? {
        switch tool {
        case .clipboard: return .setClipboard(editor.string)
        case .text: return .replaceText(editor.string)
        case .link: return .open(editor.string)
        case .network, .console, .announcements: return nil
        case .camera: return .source(sources.selectedSegment + 1, qr: editor.string)
        }
    }

    @objc private func changeSource() {
        message("")
        update()
    }

    func textDidChange(_ notification: Notification) {
        if tool == .text {
            draftTimer?.invalidate()
            draftTimer = nil
            if !editor.string.isEmpty {
                let timer = Timer(timeInterval: 30, target: self, selector: #selector(expireDraft(_:)),
                                  userInfo: nil, repeats: false)
                draftTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        message("")
        update()
    }

    @objc private func expireDraft(_ timer: Timer) {
        guard timer === draftTimer, tool == .text else { return }
        forget()
        message("Draft cleared after 30 seconds of inactivity.")
        update()
    }

    private func update() {
        let writing = !send.isHidden && reveal == nil
        if tool == .announcements {
            scroll.isHidden = reveal == nil
            summary.isHidden = reveal != nil || gate.busy
            summary.stringValue = "Choose Read to show up to 16 retained posts."
        }
        selector.isEnabled = !gate.busy
        sources.isEnabled = !gate.busy && canDrive
        editor.isEditable = !gate.busy && writing
        editor.isSelectable = editor.isEditable
        counter.isHidden = !writing
        let length = editor.string.utf8.count
        let valid = writing && draft != nil
        var issue = ""
        if length > tool.limit {
            issue = " · Text is too long"
        } else if tool == .camera && sources.selectedSegment < 0 {
            issue = length > 0 ? " · Choose a graphic" : ""
        } else if writing && length > 0 && !valid {
            switch tool {
            case .text: issue = " · Remove controls and line separators"
            case .link: issue = " · Use an encoded custom URL"
            default: issue = " · Remove null characters"
            }
        }
        let hint = tool == .camera ? "Optional QR text · " : ""
        let unit = tool == .text ? "UTF-8 bytes" : "bytes"
        let timeout = tool == .text && issue.isEmpty ? " · Draft expires after 30 seconds idle" : ""
        counter.stringValue = writing ? "\(hint)\(length) of \(tool.limit) \(unit)" + issue + timeout : ""
        counter.textColor = issue.isEmpty ? .secondaryLabelColor : .systemRed
        switch tool {
        case .clipboard: read.title = reveal == nil ? "Read" : "Hide"
        case .announcements: read.title = "Read"
        default: read.title = "Refresh"
        }
        switch tool {
        case .clipboard: read.setAccessibilityLabel(read.title + " instance clipboard text")
        case .camera: read.setAccessibilityLabel("Refresh synthetic camera status")
        case .console: read.setAccessibilityLabel("Refresh the first retained console page")
        case .announcements: read.setAccessibilityLabel(read.title + " observed accessibility posts")
        case .network: read.setAccessibilityLabel("Refresh network totals")
        case .text, .link: break
        }
        read.toolTip = tool == .console ? "Start again at the first retained page." : nil
        // Hide and Read are distinct actions. A click landing as the page
        // expires cannot accidentally request the text again.
        hide.isHidden = tool != .announcements || reveal == nil
        read.isEnabled = !gate.busy && (length == 0 || (tool == .clipboard && reveal != nil))
        nextPage.isHidden = nextCursor == nil
        nextPage.isEnabled = !gate.busy && nextCursor != nil
        clear.isEnabled = !gate.busy && (length == 0 || reveal != nil)
        send.isEnabled = !gate.busy && valid
    }

    @objc private func readOrHide() {
        if reveal != nil {
            if tool == .clipboard { hideDisclosure() }
        } else if editor.string.isEmpty, let request = tool.read {
            issue(request)
        }
    }

    @objc private func hideDisclosure() {
        guard reveal != nil else { return }
        forget()
        message("")
        update()
    }

    @objc private func clearTarget() {
        guard !clear.isHidden, clear.isEnabled else { return }
        switch tool {
        case .clipboard: issue(.clear)
        case .text where editor.string.isEmpty: issue(.clearField)
        default: break
        }
    }

    @objc private func readNewer() {
        guard let nextCursor else { return }
        switch tool {
        case .console:
            issue(.console(after: nextCursor))
        case .announcements:
            guard checkDisclosure(), let request = InstanceToolRequest.announcements(after: nextCursor) else { return }
            issue(request)
        default: break
        }
    }

    @objc private func submit() {
        guard reveal == nil, let request = draft else { return }
        issue(request)
    }

    private func issue(_ request: InstanceToolRequest) {
        guard let perform, request.allowed(commands, canDrive: canDrive),
              let id = gate.start() else { return }
        let mutation = request.mutates
        let after = request.args["after"] as? UInt64 ?? 0
        let limit = request.args["limit"] as? Int ?? AnnouncementPage.maximum
        forget()
        message(mutation ? "Sending…" : "Reading…")
        update()
        // Capture only request identity and kind. No retry or retained draft.
        perform(request) { [weak self] result in
            guard let self, self.gate.finish(id) else { return }
            switch result {
            case .value(let reply) where !mutation:
                self.show(InstanceToolReport(self.tool, reply, after: after, limit: limit))
            case .dispatched where mutation:
                self.message("Sent to this instance. Check the app for the result.")
            case .uncertain:
                self.message("No confirmation. Check the app before trying again.", error: true)
            case .noFocus:
                self.message("Select an editable field in the app first.", error: true)
            case .screenChanged:
                self.message("The screen changed. Reopen Instance Tools.", error: true)
            case .rejected:
                self.message("This instance rejected the request.", error: true)
            default:
                self.message("This tool is unavailable. Check the connection and access.", error: true)
            }
            self.update()
        }
    }

    private func displayPrivateText(_ text: String) {
        guard let disclosure = ToolDisclosure(tool), protectedAccess?() == true else { cancel(); return }
        reveal = disclosure
        editor.string = text
        editor.scrollToBeginningOfDocument(nil)
        // The check uses only local grant/stream state. Never poll the app
        // for content, including while a native menu is tracking events.
        let timer = Timer(timeInterval: 0.25, target: self, selector: #selector(checkTimer(_:)),
                          userInfo: nil, repeats: true)
        revealTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func checkTimer(_ timer: Timer) {
        if timer === revealTimer { _ = checkDisclosure() }
    }

    private func checkDisclosure() -> Bool {
        guard let reveal else { return false }
        let authorized = protectedAccess?() == true
        if reveal.visible(authorized: authorized) { return true }
        if authorized { hideDisclosure() } else { cancel() }
        return false
    }

    private func show(_ report: InstanceToolReport?) {
        switch report {
        case .clipboard(let text):
            guard !text.isEmpty else { message("The instance clipboard is empty."); return }
            message("Clipboard visible for 20 seconds.")
            displayPrivateText(text)
        case .announcements(let page):
            let count = page.lines.count == 1 ? "1 observed post" : "\(page.lines.count) observed posts"
            let loss = page.evicted == 0 ? "" : " · \(page.evicted) evicted"
            message(count + loss)
            guard !page.lines.isEmpty else { return }
            nextCursor = page.newer
            displayPrivateText(page.lines.joined(separator: "\n\n"))
        case .camera(let source, let text):
            sources.selectedSegment = source - 1
            summary.stringValue = text
            message("Camera status updated.")
        case .console(let page):
            nextCursor = page.newer
            if page.lines.isEmpty {
                summary.stringValue = "No retained events on this page."
            } else {
                let list = NSScrollView(frame: metrics.bounds)
                list.hasVerticalScroller = true
                list.autohidesScrollers = true
                list.borderType = .bezelBorder
                let events = ToolEditor(frame: NSRect(origin: .zero, size: list.contentSize))
                events.configure()
                events.isEditable = false
                events.isSelectable = false
                events.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                events.setAccessibilityLabel("Partial console events, newest first on this page")
                list.documentView = events
                metrics.addSubview(list)
                events.string = page.lines.joined(separator: "\n")
                events.scrollToBeginningOfDocument(nil)
            }
            let count = page.lines.count == 1 ? "1 event" : "\(page.lines.count) events"
            let loss = page.evicted == 0 ? "" : " · \(page.evicted) evicted"
            message("\(count) · Minimum \(page.minimum)\(loss)")
        case .network(let rows):
            for (index, row) in rows.enumerated() {
                let y = 145 - CGFloat(index) * 18
                let title = NSTextField(labelWithString: row.0)
                title.frame = NSRect(x: 0, y: y, width: 164, height: 18)
                title.textColor = .secondaryLabelColor
                metrics.addSubview(title)
                let value = NSTextField(labelWithString: row.1.formatted())
                value.alignment = .right
                value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                value.frame = NSRect(x: 164, y: y, width: 215, height: 18)
                metrics.addSubview(value)
            }
            message("Network totals updated.")
        case .unavailable:
            message("Network observation is unavailable for this app.", error: true)
        case nil:
            message("The instance returned an invalid response.", error: true)
        }
    }

    private func message(_ text: String, error: Bool = false) {
        status.textColor = error ? .systemRed : .secondaryLabelColor
        status.stringValue = text
        NSAccessibility.post(element: status, notification: .valueChanged)
    }
}
