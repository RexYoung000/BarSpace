import SwiftUI
import AppKit
import BarSpaceCore

extension ShelfItem.Kind {
    var symbol: String {
        switch self {
        case .file: "doc"
        case .text: "text.alignleft"
        case .image: "photo"
        }
    }
}

/// Accept the drag pasteboard only at drop time. Never consult the general
/// clipboard merely because the user hovered over a target.
@MainActor enum ShelfDrop {
    static func supports(_ info: NSDraggingInfo) -> Bool {
        info.draggingSourceOperationMask.contains(.copy) &&
            info.draggingSource == nil &&
            info.draggingPasteboard.availableType(from: [.fileURL]) != nil
    }

    static func receive(_ info: NSDraggingInfo, in store: ShelfStore) -> Bool {
        guard supports(info) else { return false }
        return store.capture(from: info.draggingPasteboard, filesOnly: true)
    }
}

private struct ShelfDropZone: NSViewRepresentable {
    let model: AppModel
    @Binding var targeted: Bool

    final class Receiver: NSView {
        var owner: ShelfDropZone?
        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard let owner, owner.model.prefs.isEnabled(.shelf), ShelfDrop.supports(sender) else { return [] }
            owner.targeted = true
            return .copy
        }
        override func draggingExited(_ sender: NSDraggingInfo?) { owner?.targeted = false }
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            owner?.targeted = false
            guard let owner, owner.model.prefs.isEnabled(.shelf) else { return false }
            return ShelfDrop.receive(sender, in: owner.model.shelf)
        }
    }

    func makeNSView(context: Context) -> Receiver {
        let view = Receiver()
        view.registerForDraggedTypes([.fileURL])
        return view
    }
    func updateNSView(_ view: Receiver, context: Context) { view.owner = self }
}

private struct ShelfDragHandle: NSViewRepresentable {
    let item: ShelfItem
    var begin: (() -> Void)?
    final class Source: NSView, NSDraggingSource {
        var item: ShelfItem?
        var begin: (() -> Void)?
        private var origin: NSPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .openHand)
        }
        override func mouseDown(with event: NSEvent) { origin = event.locationInWindow }
        override func mouseUp(with event: NSEvent) { origin = nil }
        override func mouseDragged(with event: NSEvent) {
            let pos = event.locationInWindow
            guard let origin, hypot(pos.x - origin.x, pos.y - origin.y) > 3 else { return }
            self.origin = nil
            begin?()
            guard let item, let writer = item.dragWriter() else { return }
            let image = NSImage(systemSymbolName: item.kind.symbol, accessibilityDescription: nil)
                ?? NSApp.applicationIconImage
            let payload = NSDraggingItem(pasteboardWriter: writer)
            let point = convert(pos, from: nil)
            payload.setDraggingFrame(CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24),
                                     contents: image)
            beginDraggingSession(with: [payload], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : []
        }
    }
    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ view: Source, context: Context) {
        view.item = item
        view.begin = begin
    }
}

/// The toolbar is already in IslandGeometry.expanded. Only visible shelf content
/// extends the window. Confirmation and success reuse the count row.
struct IslandShelfLayout {
    let enabled: Bool
    let listHeight: CGFloat
    let messageHeight: CGFloat
    var headerHeight: CGFloat { listHeight > 0 ? 28 : 0 }
    var height: CGFloat {
        let content = headerHeight + messageHeight + listHeight
        return content > 0 ? content + 8 : 0
    }

    @MainActor init(_ model: AppModel) {
        enabled = model.prefs.action(.shelf, at: .island) == .shelf
        listHeight = enabled ? CGFloat(min(4, model.shelf.items.count)) * 31 : 0
        messageHeight = enabled && model.shelf.message != nil ? 36 : 0
    }
}

struct ShelfView: View {
    let model: AppModel
    var island: IslandPresentation?
    @State private var targeted = false
    @State private var feedback: String?
    @State private var confirmation: [UUID]?
    @State private var reset: Task<Void, Never>?

    private var shelf: ShelfStore { model.shelf }
    private var available: Bool {
        island == nil ? model.prefs.isEnabled(.shelf) : model.prefs.action(.shelf, at: .island) == .shelf
    }

    private func flash(_ label: String) {
        reset?.cancel()
        feedback = label
        reset = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1250))
            if !Task.isCancelled { feedback = nil }
        }
    }

    private func capture() {
        guard available, !model.testing else { return }
        island?.pinShelf?()
        confirmation = nil
        feedback = nil
        if shelf.capture(from: .general) { flash(L10n.text("Shelf.saved")) }
    }

    var body: some View {
        Group {
            if let island {
                let layout = IslandShelfLayout(model)
                VStack(spacing: 0) {
                    IslandShortcuts(model: model, state: island, capture: capture)
                    if layout.height > 0 {
                        VStack(spacing: 0) {
                            if layout.listHeight > 0 {
                                inlineHeader.frame(height: layout.headerHeight)
                            }
                            if let note = shelf.message { warning(note).frame(height: layout.messageHeight) }
                            if layout.listHeight > 0 { items.frame(height: layout.listHeight) }
                        }
                        .padding(.horizontal, 16)
                        .frame(height: layout.height, alignment: .top)
                    }
                }
            } else {
                standalone
            }
        }
        .font(.system(size: 12))
        .onChange(of: shelf.message) { _, message in
            if message != nil { confirmation = nil; feedback = nil }
        }
        .onChange(of: shelf.items.map(\.id)) { _, ids in
            confirmation = nil
            if ids.isEmpty { feedback = nil }
        }
        .onDisappear { reset?.cancel(); feedback = nil; confirmation = nil }
    }

    @ViewBuilder private var inlineHeader: some View {
        if confirmation != nil { confirmClear }
        else {
            HStack(spacing: 6) {
                Text(L10n.text("Shelf.storage")).fontWeight(.medium)
                if let feedback { Text(feedback).foregroundStyle(.mint) }
                Spacer(minLength: 2)
                countAndClear
            }
        }
    }

    private var standalone: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button(action: capture) {
                    Label(L10n.text("Shelf.capture"), systemImage: "plus.circle.fill")
                        .padding(.horizontal, 6).frame(height: 26)
                }.buttonStyle(QuietPress())
                Spacer(minLength: 2)
                if !shelf.items.isEmpty { countAndClear }
            }
            if confirmation != nil { confirmClear }
            else if let note = shelf.message { warning(note) }
            dropZone
            if !shelf.items.isEmpty {
                items.frame(height: min(155, CGFloat(shelf.items.count) * 31))
            } else {
                Text(L10n.text("Shelf.empty")).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var countAndClear: some View {
        Text(shelf.countLabel).foregroundStyle(.secondary).monospacedDigit()
        Button(L10n.text("Shelf.clear")) {
            guard available, !shelf.items.isEmpty else { return }
            island?.pinShelf?()
            shelf.dismissMessage()
            confirmation = shelf.items.map(\.id)
        }.buttonStyle(QuietPress()).padding(.leading, 5)
            .help(L10n.text("Shelf.confirmNote"))
    }

    private var confirmClear: some View {
        HStack {
            Text(L10n.text("Shelf.confirm")).lineLimit(1)
            Spacer()
            Button(L10n.text("Shelf.clear"), role: .destructive) {
                defer { confirmation = nil }
                guard available, confirmation == shelf.items.map(\.id), shelf.message == nil else { return }
                shelf.clear()
                feedback = nil
            }
            Button(L10n.text("Shelf.cancel")) { confirmation = nil }
        }.controlSize(.small)
    }

    private func warning(_ note: String) -> some View {
        HStack {
            Hint(note, icon: "exclamationmark.triangle", warning: true)
            SmallIcon(L10n.text("Shelf.gone"), "xmark", size: 10) { shelf.dismissMessage() }
        }
    }

    private var dropZone: some View {
        HStack(spacing: 6) {
            Image(systemName: targeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
            Text(targeted ? L10n.text("Shelf.release") : feedback ?? L10n.text("Shelf.drag"))
                .lineLimit(1).minimumScaleFactor(0.82)
        }
        .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
        .frame(maxWidth: .infinity, minHeight: shelf.items.isEmpty ? 86 : 30)
        .background(targeted ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.5),
                    style: StrokeStyle(lineWidth: 0.8, dash: [4, 3])))
        .overlay { ShelfDropZone(model: model, targeted: $targeted) }
    }

    private var items: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(shelf.items) { item in
                    HStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: item.kind.symbol).foregroundStyle(.secondary).frame(width: 17)
                            Text(item.title).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }.frame(height: 30).contentShape(Rectangle())
                            .overlay(ShelfDragHandle(item: item, begin: island?.pinShelf))
                            .help(L10n.text("Shelf.dragOut"))
                        SmallIcon(L10n.text("Shelf.copy"), "doc.on.doc", size: 12) {
                            guard available, !model.testing else { return }
                            island?.pinShelf?()
                            confirmation = nil
                            if shelf.copy(item.id, to: .general) { flash(L10n.text("Shelf.copied")) }
                        }.accessibilityHint(item.title)
                        SmallIcon(L10n.text("Shelf.remove"), "xmark", size: 10) {
                            guard available else { return }
                            island?.pinShelf?()
                            shelf.remove(item.id)
                            confirmation = nil
                            feedback = nil
                        }.accessibilityHint(item.title)
                    }
                    if item.id != shelf.items.last?.id { Divider() }
                }
            }
        }
    }
}
