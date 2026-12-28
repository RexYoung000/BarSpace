import AppKit
import SwiftUI
import BarSpaceCore

/// Use a native file drag. A text path, promised file or copy of the bundle
/// could point System Settings at a different application.
@MainActor final class PermissionDragSource: NSView, NSDraggingSource {
    var appURL = Bundle.main.bundleURL
    var didDrop: (() -> Void)?
    private var origin: NSPoint?

    static func makeItem(for url: URL, at point: NSPoint, icon: NSImage) -> NSDraggingItem? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(.init(x: point.x - 18, y: point.y - 18, width: 36, height: 36), contents: icon)
        return item
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) { origin = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { origin = nil }

    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        guard let origin, hypot(point.x - origin.x, point.y - origin.y) >= 3 else { return }
        self.origin = nil
        guard let item = Self.makeItem(for: appURL, at: convert(point, from: nil),
                                       icon: NSApp.applicationIconImage) else {
            NSSound.beep()
            return
        }
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        if operation.contains(.copy) { didDrop?() }
    }
}

private struct PermissionDragArea: NSViewRepresentable {
    let appURL: URL
    let didDrop: (() -> Void)?
    func makeNSView(context: Context) -> PermissionDragSource { PermissionDragSource() }
    func updateNSView(_ view: PermissionDragSource, context: Context) {
        view.appURL = appURL
        view.didDrop = didDrop
    }
}

struct PermissionAppDrag: View {
    var appURL: URL = Bundle.main.bundleURL
    var destination: String?
    var didDrop: (() -> Void)?
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 2) {
                        Circle().frame(width: 2.5, height: 2.5)
                        Circle().frame(width: 2.5, height: 2.5)
                    }
                }
            }.foregroundStyle(.secondary)
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                .frame(width: 30, height: 30)
            Text(L10n.text("App.name")).font(.system(size: 13, weight: .semibold)).fixedSize()
            if destination != nil {
                Divider().frame(height: 16).padding(.horizontal, 2)
                Image(systemName: "arrow.up").foregroundStyle(Color.accentColor)
                Text(L10n.text("App.permission.drag")).font(.system(size: 12))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(hover ? Color.accentColor.opacity(0.11) : Color.subtle, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(hover ? Color.accentColor : .separator, lineWidth: 0.75))
        .overlay(PermissionDragArea(appURL: appURL, didDrop: didDrop))
        .onHover { hover = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.format("App.permission.dragLabel", destination ?? L10n.text("App.permission.list")))
        .accessibilityValue(L10n.text("App.name"))
        .help(L10n.text("App.permission.drag"))
    }
}

struct PermissionAppRow: View {
    var appURL: URL = Bundle.main.bundleURL
    var body: some View {
        HStack(spacing: 12) {
            PermissionAppDrag(appURL: appURL).fixedSize(horizontal: true, vertical: false)
            Hint(L10n.text("App.permission.hint"))
            Button(L10n.text("App.permission.reveal")) {
                NSWorkspace.shared.activateFileViewerSelecting([appURL])
            }.accessibilityLabel(L10n.text("App.permission.revealLabel"))
        }
        .padding(.vertical, 8)
    }
}

/// Keep the file accessible even when the privacy pane covers the settings window.
/// The strip never becomes key and does not grant or infer any permission.
@MainActor final class PermissionDragPanel {
    private var panel: NSPanel?
    private var tracking: Task<Void, Never>?

    /// Convert Quartz's top-left coordinates to AppKit screen coordinates.
    /// Stay clear of the plus/minus controls and the column of permission toggles.
    static func placement(settingsBounds bounds: CGRect, desktopTop: CGFloat) -> CGRect? {
        guard bounds.width >= 520, bounds.height >= 280, bounds.minX.isFinite, bounds.maxY.isFinite else { return nil }
        let sidebar = min(232, max(158, (bounds.width * 0.315).rounded()))
        let width = min(460, bounds.width - sidebar - 84)
        guard width >= 272 else { return nil }
        return CGRect(x: (bounds.minX + sidebar + 20).rounded(),
                      y: (desktopTop - bounds.maxY + 34).rounded(), width: width, height: 54)
    }

    private static func settingsFrame() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.systempreferences",
              let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        // No AX or screen recording request. Use only the owner, layer and bounds.
        for record in windows where record[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier
            && record[kCGWindowLayer as String] as? Int == 0 {
            guard let raw = record[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: raw),
                  let bar = placement(settingsBounds: rect, desktopTop: top),
                  NSScreen.screens.contains(where: { $0.visibleFrame.contains(bar) }) else { continue }
            return bar
        }
        return nil
    }

    func show(destination: String) {
        dismiss()
        let content = HStack(spacing: 8) {
            PermissionAppDrag(destination: destination, didDrop: { [weak self] in self?.dismiss() })
            SmallIcon(L10n.text("App.permission.close"), "xmark", size: 11) { [weak self] in self?.dismiss() }
        }
        .padding(7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.separator, lineWidth: 0.75))
        let view = NSHostingView(rootView: content)
        view.sizingOptions = []
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.title = L10n.format("App.permission.title", destination)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.hasShadow = true
        window.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = view
        panel = window
        tracking = Task { @MainActor [weak self, weak window] in
            let deadline = ContinuousClock.now + .seconds(5)
            while !Task.isCancelled {
                guard let self, let window, self.panel === window else { return }
                if let rect = Self.settingsFrame() {
                    if window.frame != rect { window.setFrame(rect, display: true) }
                    if !window.isVisible { window.orderFrontRegardless() }
                } else if window.isVisible || ContinuousClock.now >= deadline {
                    self.dismiss()
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func dismiss() {
        tracking?.cancel()
        tracking = nil
        panel?.close()
        panel = nil
    }
}
