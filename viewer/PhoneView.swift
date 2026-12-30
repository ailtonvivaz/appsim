import AppKit
import AVFoundation
import UniformTypeIdentifiers

struct Projection {
    let size: CGSize
    let rect: CGRect
    let scale: CGFloat

    init(_ size: CGSize, inside bounds: CGRect) {
        self.size = size
        scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale, height = size.height * scale
        rect = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    func point(_ position: CGPoint, clamp: Bool = false) -> CGPoint? {
        guard scale > 0, clamp || rect.contains(position) else { return nil }
        return inside(CGPoint(x: (position.x - rect.minX) / scale, y: (position.y - rect.minY) / scale))
    }

    func inside(_ point: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(point.x, size.width - 0.5)), y: max(0, min(point.y, size.height - 0.5)))
    }
}

private struct Motion {
    let geometry: Geometry
    let epoch: UInt64
    let start: CGPoint
    let time: TimeInterval
    var end: CGPoint
    var moved = false
    var secondClick = false

    var distance: CGFloat { hypot(end.x - start.x, end.y - start.y) }
}

private struct InspectionRequest {
    let id = UUID()
    let point: CGPoint
    let screen: DisplayedScreen
    let epoch: UInt64
    let deadline = now() + 3
}

enum EditingKey: String, CaseIterable {
    case selectAll = "select_all"
    case enter = "return"
    case backspace = "delete_backward"
    case copy, cut, paste
    case moveLeft = "move_left"
    case moveRight = "move_right"
    case selectLeft = "select_left"
    case selectRight = "select_right"

    static let legacy: Set<EditingKey> = [.selectAll, .enter, .backspace]

    static func negotiated(_ hello: JSON, commands: [String]) throws -> Set<EditingKey> {
        guard let advertised = hello["edit_keys"] else {
            return commands.contains("key") ? legacy : []
        }
        // A future key may be well-formed without being actionable here.
        func validName(_ name: String) -> Bool {
            name.utf8.count <= 32 &&
            name.range(of: #"^[a-z][a-z0-9]*(_[a-z0-9]+)*\z"#, options: .regularExpression) != nil
        }
        guard commands.filter({ $0 == "key" }).count == 1,
              (hello["fidelity"] as? JSON)?["key"] as? String == "focused_field",
              let names = advertised as? [String], names.allSatisfy(validName),
              Set(names).count == names.count else { throw ViewerError.invalid }
        let keys = Set(names.compactMap(EditingKey.init(rawValue:)))
        guard legacy.isSubset(of: keys) else { throw ViewerError.invalid }
        return keys
    }

    static func permits(_ args: JSON, in keys: Set<EditingKey>) -> Bool {
        guard args.count == 2, number(args["revision"]) as? UInt64 != nil,
              let name = args["key"] as? String, let key = EditingKey(rawValue: name) else { return false }
        return keys.contains(key)
    }

    static func shortcut(_ characters: String?, modifiers: NSEvent.ModifierFlags,
                         phoneFocused: Bool) -> EditingKey? {
        guard phoneFocused else { return nil }
        // Arrow events also carry numericPad and function flags.
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        switch (flags, characters?.lowercased()) {
        case (.command, "a"): return .selectAll
        case (.command, "c"): return .copy
        case (.command, "x"): return .cut
        case (.command, "v"): return .paste
        case ([], "\u{f702}"): return .moveLeft
        case ([], "\u{f703}"): return .moveRight
        case (.shift, "\u{f702}"): return .selectLeft
        case (.shift, "\u{f703}"): return .selectRight
        default: return nil
        }
    }

    func action(on geometry: Geometry, commands: Set<String>, editKeys: Set<EditingKey> = legacy) -> Action? {
        if commands.contains("key") {
            guard editKeys.contains(self) else { return nil }
            return Action("key", ["key": rawValue], geometry)
        }
        guard commands.contains("type") else { return nil }
        switch self {
        case .enter: return Action("type", ["text": "\n"], geometry)
        case .backspace: return Action("type", ["text": "\u{8}"], geometry)
        default: return nil
        }
    }
}

final class PhoneView: NSView, NSMenuItemValidation, NSMenuDelegate {
    private let title = NSTextField(labelWithString: "")
    private let record = NSButton()
    private let recording = Recording()
    private var moviePanel: NSSavePanel?
    private var recordingStarted: TimeInterval?
    private var recordingClock: Timer?
    private var recordingClosed = false
    let recordingItem = NSMenuItem(title: "Record Video…", action: #selector(toggleRecording(_:)), keyEquivalent: "r")
    private let rotate = NSButton()
    private var renderedRotation: ScreenRotation?
    let rotationItem = NSMenuItem(title: "Rotate Screen", action: #selector(rotateScreen(_:)), keyEquivalent: "r")
    private let fit = NSButton()
    private let shell = PhoneShell()
    private let video = AVSampleBufferDisplayLayer()
    private let background = CAGradientLayer()
    private let indicators = Indicators(frame: .zero)
    private let highlight = InspectionHighlight(frame: .zero)
    private(set) var inspection: Inspection?
    var inspectionRect: CGRect? { highlight.rect }
    let decrementInspected = NSButton()
    let incrementInspected = NSButton()
    private var sliderSelection: SliderSelection?
    private var inspectionRequest: InspectionRequest?
    private var inspecting = false
    private var inspectionTimer: Timer?
    private var inspectionClickCount = 0
    private var ink: StatusInk?
    private var showsStatus = true
    private var shown: DisplayedScreen?
    private var surface: Geometry? { shown?.geometry }
    private var commands: Set<String> { shown?.commands ?? [] }
    private var connected: Bool { live && shown?.subscription.active == true }
    private var interactive: Bool { connected && session.canDrive }
    private var device = DeviceState()
    private var deviceOptions: [NSMenuItem] = []
    private var preferenceMenus: [PreferenceMenu] = []
    private var permissionMenu: PermissionMenu?
    private var locationMenu: LocationMenu?
    private let tools = InstanceTools()
    private let coordinateEditor: CoordinateEditing
    private var editingLocation: UUID?
    private var permissionTimer: Timer?
    private let readOnly = NSMenuItem(title: "Read-Only Session", action: nil, keyEquivalent: "")
    private var saving = false
    private var notice: String?
    private var contact: Pointer?
    private var contactTimer: Timer?
    private var releasedAt: TimeInterval?
    private var firstTap: (epoch: UInt64, edit: UUID)?
    private var pointing: Bool { contact != nil || pointer != nil }
    // Engines without phased input receive a single completed gesture.
    private var pointer: Motion?
    private var pendingClick: Motion?
    private var clickTimer: Timer?
    private var wheel: Motion?
    private var trackpad = Trackpad()
    private var typed = ""
    private var typedEpoch: UInt64?
    private var lastEdit: UUID?
    private var keyTimer: Timer?
    private var wheelTimer: Timer?
    private var noticeTimer: Timer?
    private let session: Session
    private let livePointerEnabled: Bool
    private let makeSavePanel: @MainActor () -> NSSavePanel
    private var live = false
    private var showsFrame = true
    private var size: CGSize { surface?.size ?? CGSize(width: 402, height: 874) }
    private var projection: Projection {
        let canvas = bounds.insetBy(dx: 22, dy: 22)
        return Projection(size, inside: CGRect(x: canvas.minX, y: canvas.minY + 30,
            width: max(1, canvas.width), height: max(1, canvas.height - 30)))
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(session: Session, livePointerEnabled: Bool = true, coordinateEditor: CoordinateEditing? = nil,
         makeSavePanel: @escaping @MainActor () -> NSSavePanel = { NSSavePanel() }) {
        self.session = session
        self.livePointerEnabled = livePointerEnabled
        self.coordinateEditor = coordinateEditor ?? CoordinateSheet()
        self.makeSavePanel = makeSavePanel
        super.init(frame: .zero)
        wantsLayer = true
        background.colors = [NSColor(white: 0.17, alpha: 1).cgColor, NSColor(white: 0.07, alpha: 1).cgColor]
        layer?.addSublayer(background)
        layer?.addSublayer(shell.layer)
        video.videoGravity = .resizeAspect
        video.cornerCurve = .continuous
        video.masksToBounds = true
        video.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(video)
        highlight.isHidden = true
        highlight.wantsLayer = true
        highlight.layerContentsRedrawPolicy = .onSetNeedsDisplay
        highlight.setAccessibilityElement(false)
        addSubview(highlight)
        indicators.wantsLayer = true
        indicators.isHidden = true
        indicators.layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(indicators)
        title.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        title.stringValue = "Connecting…"
        addSubview(title)
        button(decrementInspected, "minus.circle", "Decrease the inspected value", #selector(adjustInspected(_:)))
        button(incrementInspected, "plus.circle", "Increase the inspected value", #selector(adjustInspected(_:)))
        for control in [decrementInspected, incrementInspected] {
            control.isHidden = true
            control.isEnabled = false
            control.refusesFirstResponder = true
            control.setAccessibilityLabel(control.toolTip)
        }
        button(record, "record.circle", "Record video (⇧⌘R)", #selector(toggleRecording(_:)))
        recordingItem.target = self
        recordingItem.keyEquivalentModifierMask = [.command, .shift]
        recording.onChange = { [weak self] state, message in
            self?.recordingChanged(state, message)
        }
        updateRecording()
        button(rotate, "rotate.right", ScreenRotation.unavailable.help, #selector(rotateScreen(_:)))
        button(fit, "arrow.up.left.and.arrow.down.right", "Actual size (⌘0)", #selector(actualSize(_:)))
        rotationItem.target = self
        updateRotation()
    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let notifications = NotificationCenter.default
        for event in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification] {
            if let window { notifications.removeObserver(self, name: event, object: window) }
            if let newWindow {
                notifications.addObserver(self, selector: #selector(windowInactive(_:)), name: event, object: newWindow)
            }
        }
        if window != nil {
            cancelMoviePanel()
            recording.stop()
            cancelDeviceEditors()
            dropPending()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowInactive(_ note: Notification) {
        if note.name == NSWindow.willCloseNotification {
            finishRecording()
            cancelDeviceEditors()
            permissionTimer?.invalidate()
            permissionTimer = nil
            shown?.subscription.discardQueuedInput()
        }
        // The tools sheet temporarily takes the Mac window's key status.
        // Dismissing it must not erase a failed focus dependency.
        dropPending(keepingEdit: tools.isPresented)
    }

    private func button(_ control: NSButton, _ symbol: String, _ label: String, _ action: Selector) {
        control.title = ""
        control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        control.imagePosition = .imageOnly
        control.isBordered = false
        control.contentTintColor = .secondaryLabelColor
        control.toolTip = label
        control.target = self
        control.action = action
        addSubview(control)
    }

    override func layout() {
        super.layout()
        let transform = projection
        if contact != nil && video.frame != transform.rect { cancelClick() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        background.frame = bounds
        video.frame = transform.rect
        video.cornerRadius = shell.layout(transform, framed: showsFrame)
        CATransaction.commit()
        highlight.frame = bounds
        updateHighlight()
        indicators.frame = CGRect(origin: transform.rect.origin, size: CGSize(
            width: transform.rect.width, height: (surface?.statusLayout?.height ?? 0) * transform.scale))
        indicators.needsDisplay = true
        let reserved: CGFloat = decrementInspected.isHidden ? 180 : 244
        title.frame = CGRect(x: 74, y: 11, width: max(1, bounds.width - reserved), height: 18)
        decrementInspected.frame = CGRect(x: bounds.width - 164, y: 5, width: 28, height: 28)
        incrementInspected.frame = CGRect(x: bounds.width - 132, y: 5, width: 28, height: 28)
        record.frame = CGRect(x: bounds.width - 100, y: 5, width: 28, height: 28)
        rotate.frame = CGRect(x: bounds.width - 68, y: 5, width: 28, height: 28)
        fit.frame = CGRect(x: bounds.width - 36, y: 5, width: 28, height: 28)
        updateTitle()
    }

    private func updateTitle() {
        let label = indicators.artwork == nil ? "\(Int(size.width)) × \(Int(size.height))" : "Simulated status"
        let status: String
        switch recording.state {
        case .starting: status = "Starting recording…"
        case .recording:
            let elapsed = Int(max(0, now() - (recordingStarted ?? now())))
            status = String(format: "Recording %d:%02d", elapsed / 60, elapsed % 60)
        case .finishing: status = "Finishing recording…"
        case .idle: status = live ? "\(label)   ·   \(Int((projection.scale * 100).rounded()))%" : "Connecting…"
        }
        title.stringValue = inspection?.title ?? notice ?? status
        var help = [String]()
        if indicators.artwork != nil {
            help.append("\(Int(size.width)) × \(Int(size.height)) points. Hide simulated indicators with ⌘I.")
        }
        if connected && commands.contains("hit_test") {
            help.append("Option-click the app to inspect an element without tapping it.")
        }
        if sliderSelection != nil { help.append("Use minus or plus to adjust the inspected value once.") }
        title.toolTip = help.isEmpty ? nil : help.joined(separator: " ")
    }

    private func say(_ message: String) {
        noticeTimer?.invalidate()
        notice = message
        updateTitle()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in
            self?.notice = nil
            self?.updateTitle()
        }
    }

    func fitWindow(scale: CGFloat = 1) {
        guard let window, let available = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let room = available.insetBy(dx: 10, dy: 10)
        let k = min(scale, (room.width - 44) / size.width, (room.height - 74) / size.height)
        var frame = CGRect(x: 0, y: 0, width: max(290, size.width * k + 44), height: size.height * k + 74)
        let old = window.frame
        frame.origin.x = max(room.minX, min(room.maxX - frame.width, old.midX - frame.width / 2))
        frame.origin.y = max(room.minY, min(room.maxY - frame.height, old.midY - frame.height / 2))
        window.setFrame(frame.integral, display: true)
    }

    @objc func actualSize(_ sender: Any?) { fitWindow() }

    private var canSave: Bool {
        connected && !saving && shown?.canCapture == true && canOpenSheet
    }

    private var canOpenSheet: Bool {
        editingLocation == nil && moviePanel == nil && !tools.isPresented && window?.attachedSheet == nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let choice = menuItem.representedObject as? PreferenceChoice { return canChoose(choice) }
        if let choice = menuItem.representedObject as? PermissionChoice { return canChoose(choice) }
        if let choice = menuItem.representedObject as? DeviceChoice {
            return canChoose(choice)
        }
        switch menuItem.action {
        case #selector(openTools(_:)): return canOpenTools
        case #selector(toggleServices(_:)): return canChoose(serviceToggle)
        case #selector(sendCoordinates(_:)): return canChoose(.coordinates)
        case #selector(saveScreenshot(_:)): return canSave
        case #selector(toggleRecording(_:)): return canToggleRecording
        case #selector(rotateScreen(_:)): return rotation.enabled
        case #selector(toggleIndicators(_:)): return showsFrame
        default: return true
        }
    }

    private var canToggleRecording: Bool {
        guard !recordingClosed else { return false }
        switch recording.state {
        case .idle: return connected && canOpenSheet
        case .starting, .recording: return true
        case .finishing: return false
        }
    }

    private func updateRecording() {
        let active = recording.state == .starting || recording.state == .recording
        let finishing = recording.state == .finishing
        let action = finishing ? "Finishing Recording…" : active ? "Stop Recording" : "Record Video…"
        let symbol = finishing ? "hourglass" : active ? "stop.circle.fill" : "record.circle"
        let help = finishing ? "Saving the movie" : active ? "Stop recording (⇧⌘R)" : "Record app video without audio (⇧⌘R)"
        record.image = NSImage(systemSymbolName: symbol, accessibilityDescription: action)
        record.contentTintColor = active ? .systemRed : .secondaryLabelColor
        record.toolTip = help
        record.setAccessibilityLabel(action)
        record.setAccessibilityHelp(help)
        // AppKit already disables parent-window controls during other sheets.
        record.isEnabled = !recordingClosed && (active || (!finishing && connected && moviePanel == nil))
        recordingItem.title = action
        recordingItem.toolTip = help
        recordingItem.setAccessibilityLabel(action)
        recordingItem.isEnabled = canToggleRecording
    }

    private func recordingChanged(_ state: Recording.State, _ message: String?) {
        recordingClock?.invalidate()
        recordingClock = nil
        switch state {
        case .starting:
            notice = nil
            recordingStarted = now()
        case .recording:
            let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateTitle() }
            RunLoop.main.add(clock, forMode: .common)
            recordingClock = clock
        case .finishing, .idle: recordingStarted = nil
        }
        updateRecording()
        if let message, !recordingClosed { say(message) } else { updateTitle() }
    }

    @objc func toggleRecording(_ sender: Any?) {
        guard canToggleRecording else { return }
        guard recording.state == .idle else { recording.stop(); return }
        guard let window, let selected = shown else { return }
        cancelClick()
        trackpad.cancel()
        let panel = makeSavePanel()
        moviePanel = panel
        updateRecording()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.nameFieldStringValue = "Recording.mov"
        panel.prompt = "Record"
        panel.message = "Choose a new file for app video without audio or the device frame. " +
            "Recording stops on rotation, after 10 minutes or at 512 MiB."
        panel.beginSheetModal(for: window) { [weak self, weak panel, weak window] response in
            guard let self, let panel, self.moviePanel === panel else { return }
            self.moviePanel = nil
            self.updateRecording()
            guard response == .OK, let url = panel.url, !self.recordingClosed else { return }
            guard let window, self.window === window, window.isVisible, self.connected, self.shown == selected
            else { self.say("Screen changed. Try again."); return }
            self.recording.start(to: url, on: selected)
        }
    }

    private func cancelMoviePanel() {
        guard let panel = moviePanel else { return }
        moviePanel = nil
        panel.cancel(nil)
        updateRecording()
    }

    func finishRecording(_ completion: (() -> Void)? = nil) {
        recordingClosed = true
        cancelMoviePanel()
        recording.stop(completion)
    }

    @objc func saveScreenshot(_ sender: Any?) {
        guard canSave, let window, let selected = shown else { return }
        cancelClick()
        trackpad.cancel()
        saving = true
        let panel = makeSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.nameFieldStringValue = "Screenshot.png"
        panel.message = "Save the app screen at \(selected.scale)× without the frame or simulated indicators."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { self.saving = false; return }
            guard self.live, self.shown == selected else {
                self.saving = false
                self.say("Screen changed. Try again.")
                return
            }
            self.say("Saving screenshot…")
            self.session.save(selected, to: url, current: { [weak self] in
                self?.live == true && self?.shown == selected && self?.window?.isVisible == true
            }) { [weak self] message in
                self?.saving = false
                self?.say(message)
            }
        }
    }

    @objc func toggleFrame(_ sender: NSMenuItem) {
        if contact != nil { cancelClick() }
        showsFrame.toggle()
        sender.state = showsFrame ? .on : .off
        updateHighlight()
        updateIndicators()
        needsLayout = true
    }

    @objc func toggleIndicators(_ sender: NSMenuItem) {
        showsStatus.toggle()
        sender.state = showsStatus ? .on : .off
        updateIndicators()
    }

    private func updateIndicators() {
        let next = surface.flatMap { StatusArtwork(ink, on: $0, framed: showsFrame, enabled: showsStatus) }
        guard indicators.artwork != next else { return }
        let visibilityChanged = (indicators.artwork == nil) != (next == nil)
        indicators.artwork = next
        if visibilityChanged { updateTitle() }
    }

    // A clock or style can change while the encoder has no new pixels.
    // Apply only metadata for the displayed subscription and coordinates.
    func synchronizeStatus(_ fresh: Geometry, from subscription: Subscription) {
        guard connected, subscription === shown?.subscription, let previous = surface,
              previous.hasSameCoordinates(as: fresh), previous.preferredScale == fresh.preferredScale,
              !fresh.isOlderObservation(than: previous)
        else { return }
        shown?.geometry = fresh
        if previous.statusLayout != fresh.statusLayout { needsLayout = true }
        updateIndicators()
    }

    private var rotation: ScreenRotation {
        guard connected, let shown else { return .unavailable }
        return shown.rotation.control(canDrive: session.canDrive, commands: commands)
    }

    private func updateRotation() {
        let current = rotation
        guard current != renderedRotation else { return }
        renderedRotation = current
        rotate.isEnabled = current.enabled
        rotationItem.isEnabled = current.enabled
        rotationItem.title = current.title
        rotationItem.toolTip = current.help
        rotationItem.setAccessibilityLabel(current.title)
        let symbol: String
        if case .fixed = current { symbol = "lock.rotation" } else { symbol = "rotate.right" }
        rotate.image = NSImage(systemSymbolName: symbol, accessibilityDescription: current.title) ?? rotate.image
        rotate.toolTip = current.help
        rotate.setAccessibilityLabel(current.title)
        rotate.setAccessibilityHelp(current.help)
    }

    @objc func rotateScreen(_ sender: Any?) {
        guard case .turn(let target) = rotation, let surface else { return }
        cancelMoviePanel()
        recording.stop()
        cancelClick()
        trackpad.cancel()
        flushText()
        flushScroll()
        send(Action("rotate", ["orientation": target.rawValue], surface))
    }

    private func dropPending(keepingEdit: Bool = false) {
        clearInspection()
        let interrupted = contact != nil
        trackpad.cancel()
        cancelClick()
        typed = ""
        typedEpoch = nil
        if interrupted { lastEdit = UUID() }
        else if !keepingEdit { lastEdit = nil }
        wheel = nil
        keyTimer?.invalidate()
        keyTimer = nil
        wheelTimer?.invalidate()
        wheelTimer = nil
    }

    func reconnecting(_ message: String) {
        cancelMoviePanel()
        recording.stop()
        cancelDeviceEditors()
        dropPending()
        live = false
        updateRecording()
        device = DeviceState()
        updateDeviceMenu()
        ink = nil
        updateIndicators()
        video.sampleBufferRenderer.flush()
        say(message)
    }

    func present(_ picture: Picture, _ display: DisplayedScreen) -> DisplayResult {
        let renderer = video.sampleBufferRenderer
        if renderer.status == .failed { return .failed }
        guard renderer.isReadyForMoreMediaData else { return .busy }
        let current = display.geometry
        // A control reply can have a newer revision than a same-size
        // video frame after a scene or window is replaced.
        let newer = surface.map { current.isOlderObservation(than: $0) } ?? false
        let newStream = !live || shown?.subscription != display.subscription
        if newStream || (!newer && current != surface) {
            clearInspection()
            cancelMoviePanel()
            cancelDeviceEditors()
            let changed = size != current.size
            let scale = projection.scale
            if newStream || surface?.hasSameCoordinates(as: current) != true { dropPending() }
            shown = display
            live = true
            updateRecording()
            notice = nil
            if newStream { device = DeviceState() } else { device.changeSurface() }
            refreshDevice()
            if changed && window?.styleMask.contains(.fullScreen) == false {
                fitWindow(scale: scale)
            }
            needsLayout = true
            updateTitle()
        } else if !newer && current.statusBarTime != surface?.statusBarTime {
            // Clock content does not participate in geometry equality.
            shown?.geometry = current
        }
        renderer.enqueue(picture.sample)
        if !recordingClosed { recording.receive(picture, on: display) }
        ink = picture.ink
        updateIndicators()
        return .accepted
    }

    private func send(_ action: Action, epoch: UInt64? = nil, setting: DeviceSetting? = nil,
                      change: SimulationChange? = nil, pointerEdit: EditStep? = nil) {
        guard interactive, let display = shown, action.geometry.hasSameCoordinates(as: display.geometry) else { return }
        clearInspection()
        let edit: EditStep?
        switch action.name {
        case "touch", "double_tap", "long_press": edit = EditStep(after: nil)
        case "pointer": edit = pointerEdit
        case "type", "key": edit = EditStep(after: lastEdit)
        default: edit = nil
        }
        if let edit { lastEdit = edit.id }
        guard commands.contains(action.name) else { return say("Control unavailable") }
        let preferenceIntent: (DevicePreference, UUID)?
        if PreferenceGroup(rawValue: action.name) != nil {
            guard let choice = PreferenceChoice(action: action),
                  let id = device.begin(choice, commands: commands, canDrive: canSetPreferences)
            else { return }
            preferenceIntent = (choice.preference, id)
            updateDeviceMenu()
        } else {
            preferenceIntent = nil
        }
        let intent = setting.flatMap { device.begin($0) }
        let changeID = change.flatMap {
            device.begin($0, commands: commands, canDrive: interactive, support: display.locationSupport)
        }
        if change != nil {
            guard changeID != nil else { return }
            updateDeviceMenu()
        }
        if setting != nil {
            guard intent != nil else { return }
            updateDeviceMenu()
        }
        let geometry = action.geometry
        let followSystem = setting == .appearance && action.args["value"] as? String == "system"
        let pointerID = action.name == "pointer" ? action.args["pointer_id"] as? String : nil
        let moved = action.args["phase"] as? String == "move"
        session.submit(action, on: display, epoch: epoch, edit: edit) { [weak self] message, fresh in
            guard let self, self.connected, self.shown?.subscription === display.subscription else { return }
            if let id = pointerID, self.contact?.id == id {
                if message != nil { self.cancelClick() }
                else if moved { self.contact?.acknowledgeMove() }
            }
            if let changeID {
                self.device.finishChange(id: changeID, reread: message != nil && self.commands.contains("permissions"))
            }
            if let (preference, id) = preferenceIntent {
                self.device.finishPreference(preference, id: id)
            }
            if self.shown != display {
                if changeID != nil || preferenceIntent != nil {
                    self.readDevice()
                    if let message { self.say(message) }
                }
                return
            }
            if let fresh, self.surface?.hasSameCoordinates(as: geometry) == true, self.size == fresh.size,
               fresh.revision >= geometry.revision {
                self.cancelDeviceEditors()
                self.dropPending()
                self.shown?.geometry = fresh
                self.device.changeSurface()
                self.refreshDevice()
            } else if changeID != nil || preferenceIntent != nil {
                self.readDevice()
            } else if let setting, let intent {
                self.device.finish(setting, id: intent)
                self.readDevice()
            }
            if !self.session.canDrive {
                self.dropPending()
                self.updateDeviceMenu()
            }
            if let message {
                self.say(message)
            } else if followSystem {
                self.say("System theme requested")
            } else if change == .coordinates {
                self.say("Coordinates sent")
            }
        }
    }

    private func position(_ event: NSEvent, clamp: Bool = false) -> CGPoint? {
        let location = convert(event.locationInWindow, from: nil)
        if !clamp {
            let radius = video.cornerRadius
            guard NSBezierPath(roundedRect: video.frame, xRadius: radius, yRadius: radius).contains(location)
            else { return nil }
        }
        return projection.point(location, clamp: clamp)
    }

    private func updateHighlight() {
        highlight.show(showsFrame && connected ? inspection : nil, in: projection, radius: video.cornerRadius)
    }

    private func clearInspection() {
        guard inspection != nil || inspectionRequest != nil else { return }
        inspectionRequest = nil
        inspectionTimer?.invalidate()
        inspectionTimer = nil
        inspection = nil
        setSlider(nil)
        updateHighlight()
        updateTitle()
    }

    private func setSlider(_ selection: SliderSelection?) {
        sliderSelection = selection
        for button in [decrementInspected, incrementInspected] {
            button.isHidden = selection == nil
            button.isEnabled = selection != nil
        }
        needsLayout = true
    }

    @objc private func adjustInspected(_ sender: NSButton) {
        guard sender === decrementInspected || sender === incrementInspected,
              let selected = sliderSelection else { return }
        // Consume the selection before queuing input, including when an
        // expired button action arrives after its original mouse-down.
        clearInspection()
        guard let shown, inputIdle, canOpenSheet,
              selected.valid(on: shown.geometry, epoch: shown.subscription.inputEpoch,
                             commands: commands, canDrive: interactive) else { return }
        let direction: InspectedSlider.Direction = sender === incrementInspected ? .increment : .decrement
        send(Action(adjusting: selected.slider, direction: direction), epoch: selected.epoch)
    }

    private func showInspection(_ result: Inspection, selection: SliderSelection? = nil) {
        inspection = result
        setSlider(selection)
        updateHighlight()
        updateTitle()
        let duration = selection == nil ? 2 : SliderSelection.duration
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in self?.clearInspection() }
        inspectionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // Keep at most one active read and the latest requested point. An older
    // reply must never repaint a new selection, session or geometry revision.
    private func readInspection() {
        guard !inspecting, let request = inspectionRequest else { return }
        inspecting = true
        session.inspect(request.point, on: request.screen, before: request.deadline) { [weak self] result in
            guard let self else { return }
            self.inspecting = false
            guard self.inspectionRequest?.id == request.id else { self.readInspection(); return }
            self.inspectionRequest = nil
            guard self.connected, self.shown == request.screen, self.canOpenSheet else { return }
            guard now() < request.deadline else { self.showInspection(.stale); return }
            var selection: SliderSelection?
            if let slider = result.slider, self.inputIdle, self.interactive,
               request.screen.subscription.accepts(request.epoch) {
                selection = SliderSelection(slider, epoch: request.epoch)
            }
            self.showInspection(result.inspection, selection: selection)
        }
    }

    private func cancelClick() {
        clickTimer?.invalidate()
        clickTimer = nil
        pendingClick = nil
        pointer = nil
        firstTap = nil
        finishContact(at: nil)
    }

    override func cancelOperation(_ sender: Any?) {
        if inspection != nil || inspectionRequest != nil { clearInspection() }
        else if pointing || pendingClick != nil { cancelClick() }
        else { super.cancelOperation(sender) }
    }

    private func accepts(_ press: Pointer) -> Bool {
        interactive && commands.contains("pointer") &&
            surface?.hasSameCoordinates(as: press.geometry) == true &&
            shown?.subscription.accepts(press.epoch) == true
    }

    private func beginContact(at point: CGPoint, event: NSEvent, count: Int, on display: DisplayedScreen) {
        let epoch = display.subscription.inputEpoch
        let previous = firstTap
        firstTap = nil
        // AppKit supplies the click count. Never join a second press to an
        // interrupted gesture, a previous stream, or an intervening edit.
        if count == 2 {
            guard let previous, previous.epoch == epoch, previous.edit == lastEdit else { return }
        }
        window?.makeFirstResponder(self)
        flushText()
        flushScroll()
        let press = Pointer(point, on: display.geometry, epoch: epoch, time: event.timestamp,
                            count: count, after: count == 2 ? previous?.edit : nil)
        contact = press
        let timer = Timer(timeInterval: Pointer.interval, repeats: true) { [weak self] timer in
            guard let self, self.contact?.id == press.id else { timer.invalidate(); return }
            self.pollContact()
        }
        contactTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        send(press.begin, epoch: epoch, pointerEdit: press.focus)
    }

    private func pollContact() {
        guard let press = contact, accepts(press) else { cancelClick(); return }
        let time = now()
        guard !press.expired(at: time) else { cancelClick(); return }
        if let window {
            guard window.isKeyWindow, window.attachedSheet == nil else { cancelClick(); return }
            // Allow a queued mouseUp to arrive before treating a lost
            // release outside the window as a cancellation.
            if NSEvent.pressedMouseButtons & 1 == 0 {
                if let releasedAt, time - releasedAt >= 0.1 { cancelClick() }
                else if releasedAt == nil { releasedAt = time }
                return
            }
            releasedAt = nil
        }
        if let action = contact?.move(at: time) { send(action, epoch: press.epoch) }
    }

    private func finishContact(at point: CGPoint?, time: TimeInterval = 0) {
        guard var press = contact else { return }
        contact = nil
        contactTimer?.invalidate()
        contactTimer = nil
        releasedAt = nil
        firstTap = nil
        // Block subsequent text until an end receipt confirms the focus
        // change, or another deliberate press starts a new chain.
        lastEdit = UUID()
        guard accepts(press) else { return }
        guard let point, !press.expired(at: time) else {
            send(press.cancel, epoch: press.epoch)
            return
        }
        press.update(point)
        let edit = EditStep(after: press.focus.id)
        if press.count == 1 && !press.dragged && time - press.time < 0.45 {
            firstTap = (press.epoch, edit.id)
        }
        send(press.end, epoch: press.epoch, pointerEdit: edit)
    }

    @discardableResult
    private func finishClick() -> Bool {
        guard let click = pendingClick else { return true }
        cancelClick()
        guard interactive, now() - click.time < NSEvent.doubleClickInterval + 1,
              surface?.hasSameCoordinates(as: click.geometry) == true,
              shown?.subscription.accepts(click.epoch) == true else {
            // Without a confirmed target, subsequent keys must not fall
            // through to the previously focused field.
            lastEdit = UUID()
            return false
        }
        send(Action("touch", ["x": click.start.x, "y": click.start.y], click.geometry), epoch: click.epoch)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        clearInspection()
        trackpad.cancel()
        // Reserve Option before deciding whether this grant can drive. A
        // margin, unsupported engine or canceled lookup never falls through
        // to app input, even if Option is released before the mouse button.
        if event.modifierFlags.contains(.option) {
            inspectionClickCount = event.clickCount
            cancelClick()
            guard connected, canOpenSheet, let shown, let point = position(event) else { return }
            guard commands.contains("hit_test") else { showInspection(.unavailable); return }
            inspectionRequest = InspectionRequest(point: point, screen: shown, epoch: shown.subscription.inputEpoch)
            readInspection()
            return
        }
        // An inspection can be part of AppKit's rapid click count. Start
        // the next ordinary contact at one without losing a double tap.
        if event.clickCount <= inspectionClickCount { inspectionClickCount = 0 }
        let count = event.clickCount - inspectionClickCount
        guard let point = position(event) else {
            cancelClick()
            window?.performDrag(with: event)
            return
        }
        guard interactive, let shown, !pointing, (1...2).contains(count) else {
            cancelClick()
            return
        }
        if livePointerEnabled && commands.contains("pointer") {
            beginContact(at: point, event: event, count: count, on: shown)
            return
        }
        let epoch = shown.subscription.inputEpoch
        let second = count == 2
        if second {
            // AppKit recognizes the pair. A click already committed for
            // typing or discarded on another screen cannot join this one.
            guard commands.contains("double_tap"), let first = pendingClick, first.epoch == epoch,
                  first.geometry.hasSameCoordinates(as: shown.geometry) else { cancelClick(); return }
            cancelClick()
        } else {
            finishClick()
        }
        window?.makeFirstResponder(self)
        flushText()
        flushScroll()
        pointer = Motion(geometry: shown.geometry, epoch: epoch,
                         start: point, time: event.timestamp, end: point, secondClick: second)
    }

    override func mouseDragged(with event: NSEvent) {
        if contact != nil {
            guard let point = position(event) else { cancelClick(); return }
            contact?.update(point)
            pollContact()
            return
        }
        guard var move = pointer, let p = position(event, clamp: true) else { return }
        move.end = p
        if move.distance > 6 { move.moved = true }
        pointer = move
    }

    override func mouseUp(with event: NSEvent) {
        if contact != nil {
            finishContact(at: position(event), time: event.timestamp)
            return
        }
        defer { pointer = nil }
        guard var move = pointer, shown?.subscription.accepts(move.epoch) == true,
              let p = position(event, clamp: true) else { return }
        move.end = p
        let elapsed = Int((event.timestamp - move.time) * 1000)
        if move.distance > 6 {
            swipe(move, ms: min(3900, max(80, elapsed)))
        } else if !move.moved, position(event) != nil {
            if elapsed >= 450 {
                send(Action("long_press", ["x": move.start.x, "y": move.start.y,
                                           "ms": min(3900, max(550, elapsed))], move.geometry), epoch: move.epoch)
            } else if move.secondClick {
                send(Action("double_tap", ["x": move.start.x, "y": move.start.y], move.geometry), epoch: move.epoch)
            } else {
                pendingClick = move
                // Wait only for the rest of the system's double-click
                // interval. A key or an independent click resolves it early.
                let remaining = NSEvent.doubleClickInterval - (event.timestamp - move.time)
                if commands.contains("double_tap") && remaining > 0 {
                    clickTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
                        self?.finishClick()
                    }
                } else {
                    finishClick()
                }
            }
        }
    }

    private func swipe(_ move: Motion, ms: Int) {
        send(Action("swipe", ["x": move.start.x, "y": move.start.y, "to_x": move.end.x,
                               "to_y": move.end.y, "ms": ms], move.geometry), epoch: move.epoch)
    }

    override func magnify(with event: NSEvent) {
        handleGesture(event, .magnify, event.magnification)
    }

    override func rotate(with event: NSEvent) {
        handleGesture(event, .rotate, CGFloat(event.rotation))
    }

    private func handleGesture(_ event: NSEvent, _ kind: Trackpad.Kind, _ delta: CGFloat) {
        if event.phase.contains(.began) { clearInspection(); cancelClick() }
        guard interactive, let surface, !pointing, window?.isKeyWindow == true else {
            trackpad.cancel()
            return
        }
        let anchor = event.phase.contains(.began) ? position(event) : nil
        if anchor != nil {
            flushText()
            flushScroll()
        }
        if let action = trackpad.update(kind, phase: event.phase, delta: delta, time: event.timestamp,
                                        anchor: anchor, geometry: surface) {
            send(action)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        clearInspection()
        if event.phase == .cancelled { wheel = nil; return }
        guard interactive, !pointing, !trackpad.active, let shown, event.momentumPhase.isEmpty else { return }
        if event.phase == .ended { flushScroll(); return }
        guard let point = position(event) else { return }
        if wheel == nil {
            cancelClick()
            flushText()
            wheel = Motion(geometry: shown.geometry, epoch: shown.subscription.inputEpoch,
                           start: point, time: event.timestamp, end: point)
            wheelTimer = Timer.scheduledTimer(withTimeInterval: 0.125, repeats: false) { [weak self] _ in
                self?.flushScroll()
            }
        }
        guard var move = wheel else { return }
        let k = event.hasPreciseScrollingDeltas ? 1 / projection.scale : 16
        move.end = projection.inside(CGPoint(x: move.end.x + event.scrollingDeltaX * k,
                                             y: move.end.y + event.scrollingDeltaY * k))
        wheel = move
    }

    private func flushScroll() {
        wheelTimer?.invalidate()
        defer { wheel = nil }
        if let wheel, wheel.distance >= 3, shown?.subscription.accepts(wheel.epoch) == true { swipe(wheel, ms: 110) }
    }

    private func beginEditing() -> Bool {
        guard interactive, !pointing, !trackpad.active, window?.attachedSheet == nil else { return false }
        flushScroll()
        return finishClick()
    }

    private func edit(_ key: EditingKey) {
        guard beginEditing(), let shown else { return }
        flushText()
        guard let action = key.action(on: shown.geometry, commands: shown.commands, editKeys: shown.editKeys)
        else { return say("Control unavailable") }
        send(action)
    }

    private var phoneFocused: Bool {
        canOpenSheet && (window.map { $0.isKeyWindow && $0.firstResponder === self } ?? true)
    }

    private func editingShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              let key = EditingKey.shortcut(event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
                                            phoneFocused: phoneFocused) else { return false }
        // Even an unsupported phone command is consumed here. AppKit must
        // never copy to or paste from the desktop on the phone's behalf.
        edit(key)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        editingShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard phoneFocused else { return super.keyDown(with: event) }
        clearInspection()
        if editingShortcut(event) { return }
        guard interactive, event.modifierFlags.isDisjoint(with: [.command, .control]),
              let characters = event.characters, let scalar = characters.unicodeScalars.first else {
            super.keyDown(with: event)
            return
        }
        switch scalar.value {
        case 8, 127: edit(.backspace); return
        case 3, 10, 13: edit(.enter); return
        case 0xF700...0xF8FF, 0...31: super.keyDown(with: event); return
        default: break
        }
        guard characters.utf8.count <= 512, beginEditing(), let shown else { return }
        let epoch = shown.subscription.inputEpoch
        if typedEpoch != epoch || typed.utf8.count + characters.utf8.count > 512 { flushText() }
        typedEpoch = epoch
        typed += characters
        if keyTimer == nil {
            keyTimer = Timer.scheduledTimer(withTimeInterval: 0.045, repeats: false) { [weak self] _ in
                self?.flushText()
            }
        }
    }

    private func flushText() {
        keyTimer?.invalidate()
        keyTimer = nil
        defer { typed = ""; typedEpoch = nil }
        guard !typed.isEmpty, let surface, let epoch = typedEpoch,
              shown?.subscription.accepts(epoch) == true else { return }
        send(Action("type", ["text": typed], surface), epoch: epoch)
    }
}

extension PhoneView {
    func makeDeviceMenu() -> NSMenu {
        let menu = NSMenu(title: "Device")
        menu.delegate = self
        menu.addItem(readOnly)
        for setting in DeviceSetting.allCases {
            let submenu = NSMenu(title: setting.title)
            menu.addItem(withTitle: setting.title, action: nil, keyEquivalent: "").submenu = submenu
            for choice in setting.choices {
                if choice.value == "AccessibilityM" || choice.value == "light" { submenu.addItem(.separator()) }
                let item = submenu.addItem(withTitle: choice.title, action: #selector(changeDevice(_:)),
                                           keyEquivalent: "")
                item.target = self
                item.representedObject = choice
                item.setAccessibilityLabel("\(setting.title), \(choice.title)")
                switch setting {
                case .appearance: item.toolTip = "The checkmark shows the app’s current light or dark appearance."
                case .textSize: item.toolTip = "Change Dynamic Type in the app."
                case .appState: item.toolTip = "Simulate app transitions while the process keeps running."
                }
                deviceOptions.append(item)
            }
        }
        preferenceMenus = PreferenceGroup.allCases.map {
            PreferenceMenu($0, target: self, action: #selector(changePreference(_:)))
        }
        for section in preferenceMenus { menu.addItem(section.entry) }
        let permissions = PermissionMenu(target: self, action: #selector(changePermission(_:)))
        permissions.menu.delegate = self
        permissionMenu = permissions
        menu.addItem(.separator())
        menu.addItem(permissions.entry)
        let location = LocationMenu(target: self, toggle: #selector(toggleServices(_:)), edit: #selector(sendCoordinates(_:)))
        location.menu.delegate = self
        locationMenu = location
        menu.addItem(location.entry)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Instance Tools…", action: #selector(openTools(_:)), keyEquivalent: "t").target = self
        updateDeviceMenu()
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === permissionMenu?.menu || menu === locationMenu?.menu else { refreshDevice(); return }
        refreshPermissions()
        permissionTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.refreshPermissions()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === permissionMenu?.menu || menu === locationMenu?.menu else { return }
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func refreshPermissions() {
        guard connected, commands.contains("permissions") else { return }
        device.refreshPermissions(commands: commands)
        readDevice()
    }

    private func canChoose(_ choice: PermissionChoice) -> Bool {
        canOpenSheet && device.available(choice, commands: commands, canDrive: interactive)
    }

    @objc private func changePermission(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? PermissionChoice, canChoose(choice), let surface else { return }
        prepareDeviceChange()
        send(choice.action(on: surface), change: .permission(choice))
    }

    private var serviceToggle: SimulationChange { .services(device.permissions?.locationServices != .on) }

    private func canChoose(_ change: SimulationChange) -> Bool {
        device.available(change, commands: commands, canDrive: interactive && canOpenSheet,
                         support: shown?.locationSupport ?? .invalid)
    }

    @objc private func toggleServices(_ item: NSMenuItem) {
        let change = serviceToggle
        guard case .services(let enabled) = change, canChoose(change), let surface else { return }
        prepareDeviceChange()
        send(Action("location", ["enabled": enabled], surface), change: change)
    }

    @objc private func sendCoordinates(_ item: NSMenuItem) {
        guard canChoose(.coordinates), let display = shown else { return }
        prepareDeviceChange()
        let id = UUID(), epoch = display.subscription.inputEpoch
        editingLocation = id
        updateDeviceMenu()
        coordinateEditor.present(for: window) { [weak self] fix in
            guard let self, self.editingLocation == id else { return }
            self.editingLocation = nil
            self.updateDeviceMenu()
            guard let fix else { return }
            guard self.shown == display, display.subscription.accepts(epoch),
                  self.device.available(.coordinates, commands: self.commands, canDrive: self.interactive,
                                        support: display.locationSupport) else {
                self.say("Location unavailable")
                return
            }
            self.send(fix.action(on: display.geometry), epoch: epoch, change: .coordinates)
        }
    }

    // Neither a tool sheet nor a preference change should commit input
    // that could change the app's first responder.
    private var inputIdle: Bool {
        !pointing && pendingClick == nil && typed.isEmpty && wheel == nil && !trackpad.active
    }

    private var canOpenTools: Bool {
        connected && canOpenSheet && inputIdle &&
            InstanceTools.available(commands: commands, canDrive: session.canDrive)
    }

    @objc private func openTools(_ sender: Any?) {
        guard canOpenTools, let screen = shown else { return }
        let access = session.canDrive
        let previous = lastEdit, epoch = screen.subscription.inputEpoch
        clearInspection()
        tools.present(for: window, commands: commands, canDrive: access, protectedAccess: { [weak self] in
            guard let self else { return false }
            return self.interactive && self.shown == screen && screen.subscription.accepts(epoch)
        }) { [weak self] request, reply in
            guard let self, self.tools.isPresented, self.connected, self.shown == screen,
                  self.session.canDrive == access else {
                self?.tools.cancel()
                reply(.unavailable)
                return
            }
            self.session.perform(request, on: screen, sheetEpoch: epoch, after: previous) { [weak self] result in
                guard let self, self.tools.isPresented, self.connected, self.shown == screen,
                      self.session.canDrive == access else {
                    self?.tools.cancel()
                    reply(.unavailable)
                    return
                }
                reply(result)
            }
        }
    }

    func cancelDeviceEditors() {
        tools.cancel()
        guard editingLocation != nil else { return }
        editingLocation = nil
        coordinateEditor.cancel()
    }

    private var canSetPreferences: Bool { interactive && canOpenSheet && inputIdle }

    private func canChoose(_ choice: PreferenceChoice) -> Bool {
        device.available(choice, commands: commands, canDrive: canSetPreferences)
    }

    @objc private func changePreference(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? PreferenceChoice, canChoose(choice), let surface else { return }
        send(choice.action(on: surface))
    }

    private func canChoose(_ choice: DeviceChoice) -> Bool {
        canOpenSheet && device.available(choice.setting, commands: commands, canDrive: interactive)
    }

    @objc private func changeDevice(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? DeviceChoice, canChoose(choice), let surface else { return }
        prepareDeviceChange()
        send(choice.action(on: surface), setting: choice.setting)
    }

    private func prepareDeviceChange() {
        cancelClick()
        trackpad.cancel()
        flushText()
        flushScroll()
    }

    private func updateDeviceMenu() {
        readOnly.isHidden = !connected || session.canDrive
        updateRotation()
        for section in preferenceMenus {
            section.update(device, commands: commands, connected: connected, canDrive: canSetPreferences)
        }
        permissionMenu?.update(device, commands: commands, connected: connected,
                               canDrive: interactive && canOpenSheet)
        locationMenu?.update(device, support: shown?.locationSupport ?? .missing, commands: commands,
                             connected: connected, canDrive: interactive && canOpenSheet)
        for item in deviceOptions {
            guard let choice = item.representedObject as? DeviceChoice else { continue }
            item.state = device.observed[choice.setting] == choice.value ? .on : .off
            item.isEnabled = canChoose(choice)
        }
    }

    private func refreshDevice() {
        guard connected else { return }
        device.refresh(commands: commands)
        readDevice()
    }

    private func readDevice() {
        updateDeviceMenu()
        guard connected, let display = shown, let batch = device.next() else { return }
        session.observe(batch, on: display) { [weak self] values, permissions, settings in
            guard let self, self.connected, self.shown == display else { return }
            self.device.accept(values, for: batch, permissions: permissions, preferences: settings)
            self.readDevice()
        }
    }
}
