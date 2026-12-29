import AppKit
import BarSpaceCore
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor @Observable final class ScreenshotController: NSObject {
    @ObservationIgnored private weak var output: (any ScreenshotOutput)?
    private let defaults: UserDefaults?
    private let hotKey: ScreenshotHotKey
    private let clipboardRevision: () -> Int
    private(set) var shortcut: ScreenshotShortcut?
    var issue: String?
    var options: ShotOptions {
        didSet { defaults?.set(try? JSONEncoder().encode(options), forKey: "capture.options") }
    }
    private var active = false
    private var recordingKey = false
    private var registered = false
    private var displays: [SCDisplay] = []
    private var panels: [CapturePanel] = []
    private var savePanel: NSSavePanel?
    private var job: Task<Void, Never>?
    private var toast: NSPanel?
    private var dismissal: Task<Void, Never>?
    // A staged update must wait for capture, editing, Save As and publication.
    // Cancellation is complete only after the worker's defer clears the job.
    var updateBusy: Bool { job != nil || !panels.isEmpty || savePanel != nil }

    var status: PluginStatus {
        if let issue { return .awaiting(issue) }
        if shortcut == nil { return .awaiting(L10n.text("Capture.setup")) }
        return .ready
    }

    init(
        output: any ScreenshotOutput, defaults: UserDefaults?, clipboardRevision: @escaping () -> Int,
        trigger: @escaping () -> Void
    ) {
        self.output = output
        self.defaults = defaults
        self.clipboardRevision = clipboardRevision
        hotKey = ScreenshotHotKey(trigger)
        shortcut = defaults?.data(forKey: "capture.shortcut").flatMap {
            try? JSONDecoder().decode(ScreenshotShortcut.self, from: $0)
        }
        options =
            defaults?.data(forKey: "capture.options").flatMap { try? JSONDecoder().decode(ShotOptions.self, from: $0) }
            ?? ShotOptions()
        super.init()
    }

    func enable(_ enabled: Bool) {
        guard active != enabled else { return }
        active = enabled
        recordingKey = false
        if active {
            register()
            NotificationCenter.default.addObserver(
                self, selector: #selector(interrupted(_:)),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(interrupted(_:)),
                name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        } else {
            NotificationCenter.default.removeObserver(self)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            hotKey.clear()
            registered = false
            displays.removeAll()
            cancel()
        }
    }

    func recording(_ flag: Bool) {
        recordingKey = flag
        register()
    }
    private func register() {
        hotKey.clear()
        registered = false
        guard active, !recordingKey, let shortcut else { return }
        registered = hotKey.register(shortcut)
        issue = registered ? nil : L10n.text("Capture.conflict")
    }
    func assign(_ candidate: ScreenshotShortcut?) {
        let previous = shortcut
        shortcut = candidate
        issue = nil
        register()
        if active, candidate != nil, !registered {
            shortcut = previous
            register()
            issue = L10n.text("Capture.conflict")
            return
        }
        defaults?.set(candidate.flatMap { try? JSONEncoder().encode($0) }, forKey: "capture.shortcut")
    }

    @objc private func interrupted(_ notification: Notification) {
        displays.removeAll()
        cancel()
    }

    private func snapshot(of screen: NSScreen) async throws -> (image: CGImage, bounds: CGRect) {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { throw ShotFailure.failed }
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty else { throw ShotFailure.failed }
        let width = Int((screen.frame.width * screen.backingScaleFactor).rounded())
        let height = Int((screen.frame.height * screen.backingScaleFactor).rounded())

        // A new SCStream can block for seconds waiting for the previous stream to stop.
        // Capture a display at a time in global Quartz points, without enumerating windows.
        if #available(macOS 15.2, *) {
            let image = try await ScreenshotFrameReader.singleFrame { completion in
                SCScreenshotManager.captureImage(in: bounds, completionHandler: completion)
            }
            if image.width == width, image.height == height { return (image, bounds) }
        }

        // Older systems and displays with a different output scale need explicit dimensions.
        if !displays.contains(where: { $0.displayID == id }) {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            displays = content.displays
        }
        guard let display = displays.first(where: { $0.displayID == id }) else { throw ShotFailure.failed }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false
        let image = try await ScreenshotFrameReader.capture(
            filter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
        guard image.width == width, image.height == height else { throw ShotFailure.failed }
        return (image, display.frame)
    }

    #if BARSPACE_NATIVE_TESTS
        func waitForCurrentJob() async { await job?.value }
    #endif

    func cancel() {
        job?.cancel()
        savePanel?.cancel(nil)
        savePanel = nil
        closeOverlays()
        hideFeedback()
    }
    private func closeOverlays() {
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panels.removeAll()
    }

    func capture() {
        guard active, registered, job == nil, panels.isEmpty, !recordingKey else { return }
        hideFeedback()
        job = Task {
            defer { job = nil }
            do {
                try Task.checkCancellation()
                guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                    throw ShotFailure.permission
                }
                var frozen: [(NSScreen, ShotFrame, [CGRect])] = []
                let windows =
                    (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] ?? []).compactMap { item -> CGRect? in
                        guard (item[kCGWindowLayer as String] as? Int) == 0,
                            let bounds = item[kCGWindowBounds as String] as? NSDictionary
                        else { return nil }
                        return CGRect(dictionaryRepresentation: bounds)
                    }
                for screen in NSScreen.screens {
                    try Task.checkCancellation()
                    let (image, bounds) = try await snapshot(of: screen)
                    let rects = windows.compactMap { rect -> CGRect? in
                        let r = rect.intersection(bounds)
                        return r.isEmpty ? nil : r.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                    }
                    frozen.append((screen, ShotFrame(image: image, size: screen.frame.size), rects))
                }
                try Task.checkCancellation()
                guard !frozen.isEmpty else { throw ShotFailure.failed }
                issue = nil
                for (screen, frame, rects) in frozen {
                    let view = ShotCanvas(frame: frame, windows: rects, controller: self)
                    let panel = CapturePanel(
                        contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
                    panel.level = .screenSaver
                    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                    panel.hidesOnDeactivate = false
                    panel.hasShadow = false
                    panel.acceptsMouseMovedEvents = true
                    panel.contentView = view
                    panel.setFrame(screen.frame, display: false)
                    panels.append(panel)
                    panel.orderFrontRegardless()
                    if screen.frame.contains(NSEvent.mouseLocation) {
                        panel.makeKey()
                        panel.makeFirstResponder(view)
                        view.hover(view.convert(panel.mouseLocationOutsideOfEventStream, from: nil))
                    }
                }
            } catch {
                displays.removeAll()
                if !Task.isCancelled { showError(error) }
            }
        }
    }

    func claim(_ canvas: ShotCanvas) {
        for panel in panels where panel.contentView !== canvas {
            (panel.contentView as? ShotCanvas)?.reset()
        }
    }

    func finish(_ canvas: ShotCanvas, save: Bool) {
        guard active, job == nil, savePanel == nil, let rect = canvas.selection, !rect.isEmpty else { return }
        canvas.commitText()
        var destination: URL?
        if save {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.canCreateDirectories = true
            panel.directoryURL =
                defaults?.url(forKey: "capture.folder")
                ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.dateFormat = "yyyy-MM-dd HH.mm.ss"
            panel.nameFieldStringValue = L10n.text("Capture.file") + " " + date.string(from: Date()) + ".png"
            savePanel = panel
            for window in panels { window.orderOut(nil) }
            let response = panel.runModal()
            guard active, savePanel === panel else { return }
            savePanel = nil
            guard response == .OK, let url = panel.url else {
                for window in panels { window.orderFrontRegardless() }
                canvas.window?.makeKey()
                canvas.window?.makeFirstResponder(canvas)
                return
            }
            destination = url
        }
        // Snapshot synchronously, before dismissing the selection or scheduling PNG work.
        // The host continues checking for newer copies while staging the result.
        let revision = clipboardRevision()
        let frame = canvas.source
        let marks = canvas.marks
        let shelf = options.toShelf
        let screen = canvas.window?.screen
        closeOverlays()
        job = Task {
            defer { job = nil }
            var savedFile = false
            do {
                try Task.checkCancellation()
                let file = destination
                let worker = Task.detached(priority: .userInitiated) {
                    let data = try frame.png(rect, marks: marks)
                    try Task.checkCancellation()
                    if let file { try data.write(to: file, options: .atomic) }
                    return data
                }
                let png = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                if let file {
                    savedFile = true
                    defaults?.set(file.deletingLastPathComponent(), forKey: "capture.folder")
                }
                guard let output, active else { return }
                guard clipboardRevision() == revision else { throw ShotFailure.clipboardChanged }
                let receipt = try await output.publishScreenshot(png: png, saveToShelf: shelf)
                try Task.checkCancellation()
                if case .copiedWithWarning = receipt {
                    feedback(Self.message(receipt), screen: screen, warning: true)
                } else {
                    feedback(Self.message(receipt), screen: screen)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    feedback(
                        savedFile
                            ? L10n.format("Capture.fileOnly", error.localizedDescription) : error.localizedDescription,
                        screen: screen, warning: true)
                }
            }
        }
    }

    static func message(_ receipt: ScreenshotReceipt) -> String {
        switch receipt {
        case .copied: L10n.text("Capture.copied")
        case .recorded: L10n.text("Capture.recorded")
        case .saved: L10n.text("Capture.saved")
        case .copiedWithWarning(let message): L10n.format("Capture.warning", message)
        }
    }

    private func showError(_ error: Error) {
        let denied = !CGPreflightScreenCaptureAccess()
        if !denied, error as? ShotFailure == .timedOut {
            feedback(error.localizedDescription, screen: NSScreen.main, warning: true)
            return
        }
        let message = denied ? ShotFailure.permission.localizedDescription : error.localizedDescription
        issue = message
        let alert = NSAlert()
        alert.messageText = L10n.text("Capture.title")
        alert.informativeText = message
        if denied {
            alert.addButton(withTitle: L10n.text("Capture.settings"))
            alert.addButton(withTitle: L10n.text("Capture.cancel"))
        }
        if alert.runModal() == .alertFirstButtonReturn, denied,
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        {
            NSWorkspace.shared.open(url)
        }
    }
    private func hideFeedback() {
        dismissal?.cancel()
        dismissal = nil
        toast?.orderOut(nil)
        toast = nil
    }
    private func feedback(_ message: String, screen: NSScreen?, warning: Bool = false) {
        guard let frame = screen?.visibleFrame else { return }
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.maximumNumberOfLines = 4
        label.preferredMaxLayoutWidth = min(frame.width - 64, 440)
        label.frame = CGRect(origin: CGPoint(x: 18, y: 11), size: label.fittingSize)
        let box = NSVisualEffectView(frame: CGRect(x: 0, y: 0, width: label.frame.maxX + 18, height: label.frame.maxY + 11))
        box.material = .hudWindow
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 18
        box.layer?.masksToBounds = true
        box.addSubview(label)
        let panel = NSPanel(
            contentRect: box.bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = box
        panel.setFrameOrigin(CGPoint(x: frame.midX - box.bounds.midX, y: frame.maxY - box.bounds.height - 28))
        panel.orderFrontRegardless()
        toast = panel
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(warning || message.count > 28 ? 3500 : 1500))
            if !Task.isCancelled { self?.hideFeedback() }
        }
    }
}

private final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
