import AppKit
import BarSpaceCore

/// One native target per visible row. The underlying SwiftUI view still draws
/// the mark and value, so sampling never rebuilds the buttons or their windows.
final class IslandWingButton: NSView {
    private let model: AppModel
    private let item: IslandContent
    private let open: () -> Bool
    private var pressed = false
    private(set) var hovered = false {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }

    init(frame: CGRect, model: AppModel, item: IslandContent, open: @escaping () -> Bool) {
        self.model = model
        self.item = item
        self.open = open
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        // A completely clear panel can pass through the first pointer event.
        // Keep a near-transparent hit surface even before the first hover.
        NSColor.black.withAlphaComponent(0.04).setFill()
        NSBezierPath(rect: bounds).fill()
        guard hovered else { return }
        NSColor.white.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 0.5), xRadius: 5, yRadius: 5).fill()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        _ = accessibilityPerformPress()
    }

    private var art: IslandWingArt {
        IslandWingArt(item, prefs: model.prefs, readings: model.readings, history: model.history)
    }

    override func accessibilityLabel() -> String? { art.accessibilityLabel }
    override func accessibilityValue() -> Any? { art.accessibilityValue }
    override func accessibilityPerformPress() -> Bool {
        window?.ignoresMouseEvents == false && open()
    }
}
