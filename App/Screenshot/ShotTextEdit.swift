import AppKit

extension ShotMark {
    mutating func fitText(in selection: CGRect, editing: Bool = false) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let measure = ((text.isEmpty || text.hasSuffix("\n")) ? text + " " : text) as NSString
        let content = measure.boundingRect(
            with: CGSize(width: max(1, selection.width - 12), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
        let width = min(selection.width, max(editing ? 65 : 14, ceil(content.width) + 16))
        let height = min(selection.height, max(size + 10, ceil(content.height) + 10))
        let fitted = CGRect(x: a.x, y: a.y, width: width, height: height).inside(selection)
        a = fitted.origin
        b = CGPoint(x: fitted.maxX, y: fitted.maxY)
    }
}

@MainActor final class ShotTextEdit: NSObject, NSTextViewDelegate {
    let field = NSTextView(frame: .zero)
    let shell = NSView()
    let index: Int?
    let anchor: CGPoint
    let selection: CGRect
    var mark: ShotMark
    weak var owner: ShotCanvas?

    init(_ mark: ShotMark, at index: Int?, selection: CGRect, owner: ShotCanvas) {
        self.mark = mark
        self.index = index
        self.anchor = mark.a
        self.selection = selection
        self.owner = owner
        super.init()
        shell.wantsLayer = true
        shell.layer?.cornerRadius = 10
        shell.layer?.borderWidth = 1.5
        shell.layer?.borderColor = NSColor.controlAccentColor.cgColor
        field.isRichText = false
        field.importsGraphics = false
        field.drawsBackground = false
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isContinuousSpellCheckingEnabled = false
        field.isHorizontallyResizable = false
        field.isVerticallyResizable = false
        field.textContainerInset = NSSize(width: 6, height: 4)
        field.textContainer?.lineFragmentPadding = 0
        field.textContainer?.widthTracksTextView = true
        field.string = mark.text
        field.delegate = self
        shell.addSubview(field)
        fit()
    }

    func fit() {
        mark.a = anchor
        mark.text = field.string
        mark.fitText(in: selection, editing: true)
        shell.frame = mark.box.insetBy(dx: -4, dy: -4)
        field.frame = shell.bounds.insetBy(dx: 4, dy: 4)
        if !field.hasMarkedText() {
            field.font = mark.font
            field.textColor = mark.style.ink.color
            field.insertionPointColor = mark.style.ink.color
        }
        shell.layer?.backgroundColor = mark.style.ink.contrast.withAlphaComponent(0.88).cgColor
    }
    func textDidChange(_ notification: Notification) { fit() }
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            owner?.endText(accept: false)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                owner?.commitText()
            }
            return true
        }
        return false
    }
}

extension ShotCanvas {
    func beginText(_ mark: ShotMark, at index: Int?) {
        guard let selection else { return }
        let editor = ShotTextEdit(mark, at: index, selection: selection, owner: self)
        edit = editor
        addSubview(editor.shell)
        window?.makeFirstResponder(editor.field)
        editor.field.setSelectedRange(NSRange(location: editor.field.string.utf16.count, length: 0))
        refresh()
    }
    func commitText() { endText(accept: true) }
    func endText(accept: Bool) {
        guard let editor = edit else { return }
        edit = nil
        editor.field.delegate = nil
        window?.makeFirstResponder(self)
        editor.shell.removeFromSuperview()
        guard accept else {
            refresh()
            return
        }
        var mark = editor.mark
        mark.text = editor.field.string
        let old = marks
        if !mark.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mark.fitText(in: editor.selection)
            if let index = editor.index {
                marks[index] = mark
                selected = index
            } else {
                marks.append(mark)
                selected = marks.count - 1
            }
        } else if let i = editor.index {
            marks.remove(at: i)
            selected = nil
        }
        record(old)
    }
}
