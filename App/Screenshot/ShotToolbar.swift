import AppKit
import BarSpaceCore

// Keep hints in the capture surface. A separate system tooltip window can
// appear behind the screen-level panel, and buttons are rebuilt on selection.
final class ShotToolbarHint: NSView {
    private weak var target: NSButton?
    private var pending: Task<Void, Never>?
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.95).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.setAccessibilityElement(false)
        addSubview(label)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func dismiss(for button: NSButton? = nil) {
        if let button, button !== target { return }
        pending?.cancel()
        pending = nil
        target = nil
        removeFromSuperview()
    }

    func schedule(for button: NSButton, in canvas: ShotCanvas) {
        guard target !== button else { return }
        dismiss()
        target = button
        pending = Task { [weak self, weak button, weak canvas] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, let button, let canvas, target === button, canvas.drag == nil,
                button.isDescendant(of: canvas), canvas.window != nil, let text = button.accessibilityLabel()
            else { return }
            label.stringValue = text
            label.sizeToFit()
            label.setFrameOrigin(CGPoint(x: 10, y: 5))
            let anchor = button.convert(button.bounds, to: canvas)
            let group = canvas.bars.reduce(CGRect.null) { $0.union($1.frame) }
            let safe = canvas.bounds.insetBy(dx: 6, dy: 6)
            let size = CGSize(width: label.bounds.width + 20, height: label.bounds.height + 10)
            let below = group.maxY + 7
            let above = group.minY - 7 - size.height
            let preferBelow = button.superview === canvas.bars.last
            let y = (preferBelow && below + size.height <= safe.maxY) || above < safe.minY ? below : above
            frame = CGRect(x: anchor.midX - size.width / 2, y: y, width: size.width, height: size.height).inside(safe)
            canvas.addSubview(self)
        }
    }
}

private final class ShotButton: NSButton {
    private var canvas: ShotCanvas? { superview?.superview as? ShotCanvas }
    override func mouseEntered(with event: NSEvent) {
        if let canvas { canvas.toolbarHint.schedule(for: self, in: canvas) }
    }
    override func mouseExited(with event: NSEvent) { canvas?.toolbarHint.dismiss(for: self) }
    override func mouseDown(with event: NSEvent) {
        canvas?.toolbarHint.dismiss()
        super.mouseDown(with: event)
    }
    var run: () -> Void = {}
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    @objc func invoke() { run() }
}

private final class ShotBar: NSVisualEffectView {
    private var cursorX: CGFloat = 8
    private let side: CGFloat
    init(side: CGFloat) {
        self.side = side
        super.init(frame: CGRect(x: 0, y: 0, width: 16, height: side + 12))
        appearance = NSAppearance(named: .darkAqua)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = bounds.midY
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.23).cgColor
    }
    required init?(coder: NSCoder) { nil }
    func divider() {
        let line = NSBox(frame: CGRect(x: cursorX + 5, y: 12, width: 1, height: bounds.height - 24))
        line.boxType = .separator
        addSubview(line)
        cursorX += 11
    }
    func add(
        _ name: String, _ symbol: String?, on: Bool = false, enabled: Bool = true,
        tint: NSColor? = nil, title: String = "", action: @escaping () -> Void
    ) {
        let button = ShotButton(frame: CGRect(x: cursorX + 1, y: 6, width: side, height: side))
        button.target = button
        button.action = #selector(ShotButton.invoke)
        button.run = action
        button.isBordered = false
        button.isEnabled = enabled
        button.title = title
        if title == "T" { button.font = .systemFont(ofSize: 17, weight: .medium) }
        let label = L10n.text("Capture.\(name)")
        let detail = symbol == "plus" ? "+" : symbol == "minus" ? "−" : title
        let hint = (name == "size" || name == "start") ? label + " " + detail : label
        button.setAccessibilityLabel(hint)
        button.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                             owner: button, userInfo: nil))
        button.wantsLayer = true
        button.layer?.cornerRadius = side / 2
        button.layer?.backgroundColor = on && tint == nil ? NSColor.systemBlue.cgColor : nil
        if let tint, on {
            button.layer?.borderWidth = 1.5
            button.layer?.borderColor = (tint == .white ? NSColor.systemBlue : NSColor.white).cgColor
        }
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: hint)?
                .withSymbolConfiguration(.init(pointSize: min(16, side * 0.55), weight: .medium))
            button.imagePosition = .imageOnly
        }
        button.contentTintColor = tint ?? .white
        addSubview(button)
        cursorX += side + 2
        setFrameSize(CGSize(width: cursorX + 8, height: bounds.height))
    }
}

extension ShotCanvas {
    func layoutBars() {
        toolbarHint.dismiss()
        bars.forEach { $0.removeFromSuperview() }
        bars = []
        guard let r = selection, drag == nil else { return }
        let side = min(35, floor((bounds.width - 70) / 13) - 2)
        let main = ShotBar(side: max(18, side))
        for item in ShotTool.allCases {
            main.add(
                item.rawValue, item == .text ? nil : item.symbol, on: item == tool,
                title: item == .text ? "T" : ""
            ) { [weak self] in self?.choose(item) }
        }
        main.divider()
        main.add("undo", "arrow.uturn.backward", enabled: canUndo) { [weak self] in self?.undoMark(false) }
        main.add("redo", "arrow.uturn.forward", enabled: canRedo) { [weak self] in self?.undoMark(true) }
        main.divider()
        main.add("shelf", "rectangle.topthird.inset.filled", on: controller.options.toShelf) { [weak self] in
            self?.controller.options.toShelf.toggle()
            self?.refresh()
        }
        main.divider()
        main.add("save", "square.and.arrow.down") { [weak self] in
            if let self { controller.finish(self, save: true) }
        }
        main.add("cancel", "xmark") { [weak self] in self?.controller.cancel() }
        main.add("done", "checkmark", on: true) { [weak self] in
            if let self { controller.finish(self, save: false) }
        }
        bars.append(main)
        if let tool {
            let palette = ShotBar(side: min(28, max(17, side)))
            for (index, size) in tool.sizes.enumerated() {
                palette.add("size", nil, on: style.size == index, title: String(Int(size))) { [weak self] in
                    self?.restyle { $0.size = index }
                }
            }
            let alternate: (String, String)? =
                switch tool {
                case .rect, .ellipse: ("fill", "paintbrush.fill")
                case .arrow: ("double", "arrow.left.and.right")
                case .text: ("bold", "bold")
                default: nil
                }
            if let (name, icon) = alternate {
                palette.add(name, icon, on: style.alternate) { [weak self] in self?.restyle { $0.alternate.toggle() } }
            }
            if tool == .text {
                palette.add("background", "character.textbox", on: style.background) { [weak self] in
                    self?.restyle { $0.background.toggle() }
                }
            }
            if tool == .number {
                palette.add("start", "minus", enabled: style.start > 1) { [weak self] in self?.restyle { $0.start -= 1 } }
                palette.add("start", nil, title: String(style.start)) { [weak self] in self?.restyle { $0.start = 1 } }
                palette.add("start", "plus", enabled: style.start < 99) { [weak self] in self?.restyle { $0.start += 1 } }
            }
            if tool != .mosaic {
                palette.divider()
                for ink in ShotInk.allCases {
                    palette.add(ink.rawValue, "circle.fill", on: style.ink == ink, tint: ink.color) { [weak self] in
                        self?.restyle { $0.ink = ink }
                    }
                }
            }
            bars.append(palette)
        }
        let total = bars.reduce(CGFloat(0)) { $0 + $1.bounds.height + 8 }
        let safe = bounds.insetBy(dx: 8, dy: 8)
        var y = r.maxY + 14
        if y + total > safe.maxY {
            y = r.minY - total - 6
            if y < safe.minY { y = max(safe.minY, r.maxY - total - 8) }
        }
        let left = CGRect(x: r.maxX - main.bounds.width, y: y, width: main.bounds.width, height: total).inside(safe).minX
        if let edit, edit.shell.frame.intersects(CGRect(x: left, y: y, width: main.bounds.width, height: total)) {
            y = edit.shell.frame.midY > safe.midY ? safe.minY + 22 : safe.maxY - total
        }
        for bar in bars {
            bar.setFrameOrigin(CGPoint(x: left + (main.bounds.width - bar.bounds.width) / 2, y: y))
            y += bar.bounds.height + 8
            addSubview(bar)
        }
    }
}
