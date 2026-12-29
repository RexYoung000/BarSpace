import AppKit
import SwiftUI
import BarSpaceCore

private final class DetailPanel: NSPanel {
    let navigation = SettingsNavigation()
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
        navigation.update(event.type, keyCode: event.type == .keyDown ? event.keyCode : nil)
        super.sendEvent(event)
    }
}

@MainActor final class PanelController {
    private let model: AppModel
    private var window: DetailPanel?
    private let size = PanelSize()
    private var local: Any?
    private var global: Any?
    private var focus: NSObjectProtocol?
    private(set) var origin: MenuAnchor?
    var isVisible: Bool { window?.isVisible == true }
    // A file drag begins with a press in Finder. Keep its destination available
    // until the user explicitly closes it, switches tools or presses Escape.
    var staysForFileDrop: Bool { model.panel == .detail(.shelf) && model.prefs.isEnabled(.shelf) }
    var onDismiss: (() -> Void)?
    var insideStatus: ((CGPoint) -> Bool)?

    init(_ model: AppModel) { self.model = model }

    func show(_ route: PanelRoute, anchor: MenuAnchor) {
        let panel = prepare(route, anchor: anchor)
        panel.orderFrontRegardless()
        panel.makeKey()
        observeIfNeeded()
    }

    /// Construct, measure and place the content before presenting it or acquiring
    /// any input monitors. This step can also be inspected completely offscreen.
    func prepare(_ route: PanelRoute, anchor: MenuAnchor) -> NSPanel {
        let panel = window ?? makePanel()
        window = panel
        origin = anchor
        model.panel = route
        panel.title = L10n.format("UI.window.title", L10n.text("App.name"), route.title)
        let maxWidth = min(400, max(120, anchor.screen.visibleFrame.width - 12))
        let body = PanelView(model: model, size: size, route: route, navigation: panel.navigation) { [weak self] value in
            guard self?.model.panel == route else { return }
            self?.resize(value)
        }
        // Measure the same SwiftUI content before showing the window, avoiding a tall
        // placeholder on the first click. Later status/permission changes can resize it.
        // Release the measurement view and its temporary AppKit objects before
        // the visible hosting view allocates its own layout and backing layers.
        let wanted = autoreleasepool {
            let probe = NSHostingView(rootView: body.contents.frame(width: maxWidth))
            return ceil(probe.fittingSize.height) + 7
        }
        let view = NSHostingView(rootView: body)
        view.sizingOptions = []
        panel.contentView = view
        resize(wanted)
        return panel
    }

    func reposition(_ anchor: MenuAnchor) {
        origin = anchor
        resize(size.height)
    }

    private func resize(_ value: CGFloat) {
        guard let panel = window, let origin, value > 20, value.isFinite else { return }
        let result = PopoverPlacement(anchor: origin.column, panel: .init(width: 400, height: value),
                                      visible: origin.screen.visibleFrame)
        let pointer = origin.pointsToItem ? result.arrowX : nil
        if size.tip != pointer { size.tip = pointer }
        if size.height != value { size.height = value }
        if size.maximum != result.frame.height { size.maximum = result.frame.height }
        if panel.frame != result.frame {
            panel.setFrame(result.frame, display: true)
            panel.invalidateShadow()
        }
    }

    func close() {
        guard let panel = window else { return }
        if let local { NSEvent.removeMonitor(local); self.local = nil }
        if let global { NSEvent.removeMonitor(global); self.global = nil }
        if let focus { NotificationCenter.default.removeObserver(focus); self.focus = nil }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        window = nil
        origin = nil
        model.panel = nil
        onDismiss?()
    }

    private func makePanel() -> DetailPanel {
        let window = DetailPanel(contentRect: .init(x: 0, y: 0, width: 400, height: 350),
                                 styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        window.level = .popUpMenu
        window.backgroundColor = .clear
        window.isOpaque = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.hasShadow = true
        window.animationBehavior = .none
        window.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }

    private func observeIfNeeded() {
        guard local == nil else { return }
        local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) {
            [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53, self.window?.isKeyWindow == true {
                    if !event.isARepeat { self.close() }
                    return nil
                }
            } else if !self.staysForFileDrop && event.window !== self.window && self.insideStatus?(NSEvent.mouseLocation) != true {
                self.close()
            }
            return event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in
            guard let self, !self.staysForFileDrop, self.insideStatus?(NSEvent.mouseLocation) != true else { return }
            self.close()
        }
        focus = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                        object: window, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.staysForFileDrop, self.window?.isKeyWindow == false,
                      self.insideStatus?(NSEvent.mouseLocation) != true else { return }
                self.close()
            }
        }
    }
}
