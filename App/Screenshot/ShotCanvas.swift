import AppKit
import BarSpaceCore

@MainActor final class ShotCanvas: NSView {
    let source: ShotFrame
    let windows: [CGRect]
    unowned let controller: ScreenshotController
    var selection: CGRect?
    var marks: [ShotMark] = []
    var selected: Int?
    var tool: ShotTool?
    var style: ShotStyle {
        if let edit { return edit.mark.style }
        if let selected { return marks[selected].style }
        return tool.map { controller.options[$0] } ?? ShotStyle()
    }
    var edit: ShotTextEdit?
    var bars: [NSView] = []
    let toolbarHint = ShotToolbarHint()
    private var back: [[ShotMark]] = []
    private var forward: [[ShotMark]] = []
    var canUndo: Bool { !back.isEmpty }
    var canRedo: Bool { !forward.isEmpty }
    var pointer: CGPoint?
    var highlight: CGRect?
    private var spaceHeld = false
    private var origin = CGPoint.zero
    private var before: [ShotMark] = []
    enum Drag {
        case select
        case move(CGRect)
        case resize(CGRect, Int)
        case create
        case transform(Int, Int?)
    }
    var drag: Drag?
    var choosing: Bool {
        switch drag {
        case .select, .resize: true
        default: selection == nil
        }
    }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: ShotFrame, windows: [CGRect], controller: ScreenshotController) {
        self.source = frame
        self.windows = windows
        self.controller = controller
        super.init(frame: CGRect(origin: .zero, size: frame.size))
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
                owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { nil }
    override func cursorUpdate(with event: NSEvent) {
        updatePointer(convert(event.locationInWindow, from: nil))
    }

    private func updatePointer(_ point: CGPoint) {
        if drag == nil {
            guard bounds.contains(point), !bars.contains(where: { $0.frame.contains(point) }),
                edit?.shell.frame.contains(point) != true else { return }
        }
        if window?.isVisible == true { pointerCursor(at: point).set() }
    }

    func pointerCursor(at p: CGPoint) -> NSCursor {
        guard let rect = selection else { return .crosshair }
        switch drag ?? handleTarget(at: p, in: rect) {
        case .resize(let original, let index):
            if index.isMultiple(of: 2) {
                let fixed = original.anchors[(index + 4) % 8]
                if p.x != fixed.x && p.y != fixed.y {
                    return Self.resizeCursors[(p.x < fixed.x) == (p.y < fixed.y) ? 0 : 2]
                }
            }
            return Self.resizeCursors[index]
        case .transform(let i, let index?):
            return marks[i].tool == .arrow ? .crosshair : Self.resizeCursors[index]
        case .move, .transform: return drag == nil ? .openHand : .closedHand
        case .create, .select: return .crosshair
        case nil:
            guard rect.contains(p) else { return .crosshair }
            if tool == nil || marks.contains(where: { $0.hits(p) }) { return .openHand }
            return tool == .text ? .iBeam : .crosshair
        }
    }

    // Match CGRect.anchors, clockwise from top left in our flipped view.
    private static let resizeCursors: [NSCursor] = {
        if #available(macOS 15, *) {
            let positions: [NSCursor.FrameResizePosition] = [
                .topLeft, .top, .topRight, .right, .bottomRight, .bottom, .bottomLeft, .left
            ]
            return positions.map { .frameResize(position: $0, directions: .all) }
        }
        let down = diagonalCursor(rising: false), up = diagonalCursor(rising: true)
        return [down, .resizeUpDown, up, .resizeLeftRight, down, .resizeUpDown, up, .resizeLeftRight]
    }()

    private static func diagonalCursor(rising: Bool) -> NSCursor {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: rising ? 20 - y : y) }
            let path = NSBezierPath()
            path.move(to: point(4, 4))
            path.line(to: point(16, 16))
            for tip: CGFloat in [4, 16] {
                path.move(to: point(10, tip))
                path.line(to: point(tip, tip))
                path.line(to: point(tip, 10))
            }
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            NSColor.white.setStroke()
            path.lineWidth = 4
            path.stroke()
            NSColor.black.setStroke()
            path.lineWidth = 2
            path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 10, y: 10))
    }

    func reset() {
        endText(accept: false)
        selection = nil
        highlight = nil
        pointer = nil
        tool = nil
        selected = nil
        marks = []
        back = []
        forward = []
        before = []
        drag = nil
        spaceHeld = false
        refresh()
    }
    func refresh() {
        needsDisplay = true
        layoutBars()
    }
    func record(_ previous: [ShotMark]) {
        if previous != marks {
            back.append(previous)
            if back.count > 80 { back.removeFirst() }
            forward = []
        }
        refresh()
    }
    func undoMark(_ redo: Bool) {
        commitText()
        if redo, let state = forward.popLast() {
            back.append(marks)
            marks = state
        } else if !redo, let state = back.popLast() {
            forward.append(marks)
            marks = state
        }
        selected = nil
        refresh()
    }
    func choose(_ next: ShotTool) {
        commitText()
        selected = nil
        tool = tool == next ? nil : next
        refresh()
    }
    func restyle(_ update: (inout ShotStyle) -> Void) {
        guard let tool else { return }
        var value = style
        update(&value)
        controller.options[tool] = value
        if let edit {
            edit.mark.style = value
            edit.fit()
            window?.makeFirstResponder(edit.field)
            refresh()
        } else if let selected {
            let old = marks
            marks[selected].style = value
            if tool == .text, let selection { marks[selected].fitText(in: selection) }
            if tool == .number, old[selected].style.start != value.start { marks[selected].text = String(value.start) }
            record(old)
        } else {
            refresh()
        }
    }
    func hover(_ p: CGPoint) {
        guard selection == nil, drag == nil else { return }
        pointer = p
        highlight = windows.first { $0.contains(p) }.map(source.aligned)
        needsDisplay = true
    }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updatePointer(point)
        hover(point)
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        toolbarHint.dismiss()
        guard drag == nil else { return }
        pointer = nil
        highlight = nil
        needsDisplay = true
    }
    private func handle(_ points: [CGPoint], at p: CGPoint) -> Int? {
        var best: Int?
        var distance: CGFloat = 7
        for (index, point) in points.enumerated() {
            let d = hypot(point.x - p.x, point.y - p.y)
            if d <= distance {
                best = index
                distance = d
            }
        }
        return best
    }

    private func handleTarget(at p: CGPoint, in rect: CGRect) -> Drag? {
        if spaceHeld, rect.contains(p) { return .move(rect) }
        if edit == nil, let i = selected, let h = handle(marks[i].handles, at: p) { return .transform(i, h) }
        if let h = handle(rect.anchors, at: p) { return .resize(rect, h) }
        return nil
    }
    override func mouseDown(with event: NSEvent) {
        let p = bounds.limited(convert(event.locationInWindow, from: nil))
        controller.claim(self)
        if let window, window.isVisible { window.makeKey() }
        commitText()
        window?.makeFirstResponder(self)
        origin = p
        before = marks
        pointer = p
        defer {
            refresh()
            if drag != nil { updatePointer(p) }
        }
        guard let r = selection else {
            highlight = windows.first { $0.contains(p) }.map(source.aligned)
            drag = .select
            return
        }
        if let target = handleTarget(at: p, in: r) {
            if case .resize = target { selected = nil }
            drag = target
        } else if !r.contains(p) {
            selected = nil
        } else if let i = marks.indices.reversed().first(where: { marks[$0].hits(p) }) {
            selected = i
            tool = marks[i].tool
            if tool == .text && event.clickCount == 2 { beginText(marks[i], at: i) } else { drag = .transform(i, nil) }
        } else if event.clickCount == 2 {
            controller.finish(self, save: false)
        } else if let tool {
            selected = nil
            let value = controller.options[tool]
            var mark = ShotMark(tool: tool, style: value, a: p, b: p)
            if tool == .text {
                beginText(mark, at: nil)
                return
            }
            if tool == .number {
                let last = marks.filter { $0.tool == .number }.compactMap { Int($0.text) }.max() ?? 0
                mark.text = String(max(value.start, last + 1))
                let fitted = mark.box.inside(r)
                mark.a = CGPoint(x: fitted.midX, y: fitted.midY)
            }
            if tool == .pen { mark.path = [p] }
            marks.append(mark)
            selected = marks.count - 1
            drag = .create
        } else {
            selected = nil
            drag = .move(r)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let p = bounds.limited(convert(event.locationInWindow, from: nil))
        let dx = p.x - origin.x
        let dy = p.y - origin.y
        pointer = p
        defer {
            needsDisplay = true
            updatePointer(p)
        }
        switch drag {
        case .select:
            if hypot(dx, dy) > 2 {
                highlight = nil
                selection = source.aligned(.between(origin, p))
            }
        case .move(let r):
            moveSelection(from: r, by: dx, dy)
        case .resize(let r, let h):
            let next = source.aligned(r.stretching(h, to: p))
            if !next.isEmpty { selection = next }
        case .transform(let i, let h):
            guard let r = selection else { return }
            let old = before[i]
            if let h {
                marks[i] = old.resized(h, to: r.limited(p))
            } else {
                let target = old.box.offsetBy(dx: dx, dy: dy).inside(r)
                marks[i] = old.moved(target.minX - old.box.minX, target.minY - old.box.minY)
            }
        case .create:
            guard let i = selected, let r = selection else { return }
            let t = marks[i].tool
            var end = r.limited(p)
            if event.modifierFlags.contains(.shift) {
                if t == .rect || t == .ellipse {
                    let length = min(abs(end.x - origin.x), abs(end.y - origin.y))
                    end = CGPoint(x: origin.x + (dx < 0 ? -length : length), y: origin.y + (dy < 0 ? -length : length))
                } else if t == .arrow {
                    let step = CGFloat.pi / 4
                    let angle = (atan2(dy, dx) / step).rounded() * step
                    end = r.limited(
                        CGPoint(x: origin.x + cos(angle) * hypot(dx, dy), y: origin.y + sin(angle) * hypot(dx, dy)))
                }
            }
            if t == .pen { marks[i].path.append(end) }
            if t != .number { marks[i].b = end }
        }
    }
    private func moveSelection(from r: CGRect, by dx: CGFloat, _ dy: CGFloat) {
        selection = source.aligned(r.offsetBy(dx: dx, dy: dy).inside(bounds))
    }
    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        switch drag {
        case .select:
            if selection == nil { selection = highlight ?? bounds }
            if selection?.isEmpty == true { selection = nil }
            highlight = nil
        case .create, .transform:
            if case .create = drag, let i = selected {
                let mark = marks[i]
                if mark.tool != .number
                    && (mark.tool == .pen ? mark.path.count < 2 : mark.tool == .arrow ? mark.a == mark.b : mark.box.isEmpty)
                {
                    marks = before
                    selected = nil
                }
            }
            record(before)
        default: break
        }
        before = []
        refresh()
        updatePointer(convert(event.locationInWindow, from: nil))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        if edit != nil && event.charactersIgnoringModifiers?.lowercased() != "s" { return false }
        guard drag == nil else { return true }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "z": undoMark(event.modifierFlags.contains(.shift))
        case "c": controller.finish(self, save: false)
        case "s": controller.finish(self, save: true)
        default: return false
        }
        return true
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            controller.cancel()
            return
        }
        guard let r = selection, drag == nil else { return }
        let n: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 36, 76: if !event.isARepeat { controller.finish(self, save: false) }
        case 49:
            spaceHeld = true
            updatePointer(convert(event.locationInWindow, from: nil))
            return
        case 51, 117:
            if let selected {
                let old = marks
                marks.remove(at: selected)
                self.selected = nil
                record(old)
            }
        case 123: moveSelection(from: r, by: -n / source.sx, 0)
        case 124: moveSelection(from: r, by: n / source.sx, 0)
        case 125: moveSelection(from: r, by: 0, n / source.sy)
        case 126: moveSelection(from: r, by: 0, -n / source.sy)
        default: return
        }
        refresh()
    }
    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spaceHeld = false
            updatePointer(convert(event.locationInWindow, from: nil))
        }
    }
}
