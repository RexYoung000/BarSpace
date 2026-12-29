import AppKit
import SwiftUI
import BarSpaceCore
import Testing

@Suite("灵动岛同页存放栏", .serialized)
@MainActor struct IslandInlineTests {
    @Test func accessibleNetworkValueIncludesBothDirections() {
        var data = Readings()
        data.values[.upload] = 640_000
        data.values[.download] = 1_400_000
        let spoken = PluginID.network.islandReading(data)
        for key in [Field.download, .upload] {
            #expect(spoken.contains(key.title) && spoken.contains(data.string(key)))
        }
    }

    @Test func glassKeepsIslandActionsAccessibleWhenOpacityChanges() async throws {
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        let state = IslandPresentation()
        let geometry = IslandGeometry(screen: .init(x: 0, y: 0, width: 1440, height: 900), topInset: 32,
                                      leading: .init(x: 0, y: 868, width: 620, height: 32),
                                      trailing: .init(x: 820, y: 868, width: 620, height: 32),
                                      showLeft: true, showRight: true, showMetrics: true)
        state.geometry = geometry
        state.visible = true
        state.phase = .open
        state.trigger = { [weak state] in state?.phase = .pinned }
        state.dismiss = { [weak state] in state?.phase = .resting }
        var route: PanelRoute?
        state.jump = { route = $0 }
        let bounds = CGRect(origin: .zero, size: geometry.expandedFrame(shelf: IslandShelfLayout(model)).size)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: IslandView(model: model, state: state).environment(\.accessibilityEnabled, true))
        view.sizingOptions = []
        window.contentView = view
        view.frame = bounds
        view.layoutSubtreeIfNeeded()

        func button(_ title: String, in view: NSView) -> AnyObject? {
            let elements = (view.accessibilityChildren() ?? []).map { $0 as AnyObject }
            return elements.first {
                $0.accessibilityRole?() == .button &&
                ($0.accessibilityLabel?() == title || $0.accessibilityTitle?() == title)
            }
        }
        for value in [100, 70] {
            model.change { $0.panelOpacity = value }
            try await Task.sleep(for: .milliseconds(100))
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: bounds))
            view.cacheDisplay(in: bounds, to: image)
            let detail = try #require(button(L10n.format("UI.island.details", PluginID.network.title), in: view))
            route = nil
            _ = detail.accessibilityPerformPress?()
            #expect(route == .detail(.network))
            let control = try #require(button(L10n.text(value == 100 ? "UI.island.pin" : "UI.island.collapse"), in: view))
            _ = control.accessibilityPerformPress?()
            #expect(state.phase == (value == 100 ? .pinned : .resting))
            #expect(view.frame == bounds && !window.isVisible)
        }
    }

    @Test func verticalRowsGrowToThreeAndRespectVisibility() throws {
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        model.change { prefs in
            for id in PluginID.metrics { prefs.show(id, at: .island, false) }
        }
        try #require(model.prefs.islandItems.isEmpty)
        let geometry = IslandGeometry(screen: .init(x: 0, y: 0, width: 1280, height: 800),
                                      topInset: 0, leading: nil, trailing: nil, showLeft: false,
                                      showRight: false, showMetrics: false, menuBarBottom: 774)
        @MainActor func frame() -> CGRect { geometry.expandedFrame(shelf: IslandShelfLayout(model)) }
        let empty = frame()
        #expect(model.shelf.countLabel == expectedLabel("0 项", "0 items"))
        #expect(empty == geometry.expanded && empty.maxY == 774)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var previous = empty
        for index in 1...5 {
            board.clearContents()
            try #require(board.setString("Fixture \(index)", forType: .string))
            try #require(model.shelf.capture(from: board))
            if index == 1 { #expect(model.shelf.countLabel == expectedLabel("1 项", "1 item")) }
            if index == 2 { #expect(model.shelf.countLabel == expectedLabel("2 项", "2 items")) }
            let next = frame()
            #expect(next.maxY == empty.maxY && next.width == empty.width)
            if index <= 3 { #expect(next.height == empty.height + 40 + CGFloat(index) * 58) }
            else { #expect(next == previous) }
            previous = next
        }
        let ids = model.shelf.items.map(\.id)
        try #require(ids.count == 5)
        model.shown(.shelf, .island).wrappedValue = false
        #expect(frame() == empty && model.shelf.items.map(\.id) == ids)
        model.shown(.shelf, .island).wrappedValue = true
        #expect(frame() == previous)
        model.shelf.remove(ids[0])
        #expect(frame() == previous)
        model.shelf.remove(ids[1])
        #expect(frame() == previous)
        model.shelf.remove(ids[2])
        #expect(frame().height == empty.height + 40 + 2 * 58)
        model.shelf.remove(ids[3])
        #expect(frame().height == empty.height + 40 + 58)
        model.shelf.remove(ids[4])
        #expect(frame() == empty)
        try #require(model.shelf.capture(from: board))
        model.enabled(.shelf).wrappedValue = false
        #expect(frame() == empty && model.shelf.items.isEmpty)
    }

    @Test func wheelOverTextAndButtonsScrollsTheSameList() async throws {
        let model = AppModel()
        let board = NSPasteboard.withUniqueName()
        defer { model.stop(); board.releaseGlobally() }
        try #require(model.testing)
        for index in 1...8 {
            board.clearContents()
            if index == 7 {
                let thumb = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32))
                let data = try #require(thumb.representation(using: .png, properties: [:]))
                try #require(board.setData(data, forType: .png))
            } else {
                try #require(board.setString("Line \(index) · a longer clipboard preview", forType: .string))
            }
            try #require(model.shelf.capture(from: board))
        }
        let state = IslandPresentation()
        state.visible = true
        state.phase = .pinned
        let geometry = IslandGeometry(screen: .init(x: 0, y: 0, width: 1280, height: 800),
                                      topInset: 0, leading: nil, trailing: nil, showLeft: false,
                                      showRight: false, showMetrics: !model.prefs.islandItems.isEmpty, menuBarBottom: 774)
        state.geometry = geometry
        let bounds = CGRect(origin: .zero, size: geometry.expandedFrame(shelf: IslandShelfLayout(model)).size)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: IslandView(model: model, state: state))
        view.sizingOptions = []
        window.contentView = view
        view.frame = bounds
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        func scroller(_ root: NSView) -> NSScrollView? {
            if let scroll = root as? NSScrollView { return scroll }
            for child in root.subviews { if let found = scroller(child) { return found } }
            return nil
        }
        let scroll = try #require(scroller(view))
        let document = try #require(scroll.documentView)
        try #require(document.bounds.height > scroll.contentSize.height)
        let frame = scroll.convert(scroll.bounds, to: nil)
        let base = scroll.contentView.bounds.origin.y
        let thumbnail = try #require(view.hitTest(CGPoint(x: frame.minX + 25, y: frame.midY)))
        let title = try #require(view.hitTest(CGPoint(x: frame.minX + 85, y: frame.midY)))
        let buttons = try #require(view.hitTest(CGPoint(x: frame.maxX - 48, y: frame.midY)))
        #expect(thumbnail === title && thumbnail is any NSDraggingSource)
        #expect(buttons !== thumbnail)
        func wheel(x: CGFloat, delta: Int32) throws {
            let point = CGPoint(x: x, y: frame.midY)
            let hit = try #require(view.hitTest(point))
            // Local responder delivery only. Never post input to the desktop.
            let raw = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                           wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            let event = try #require(NSEvent(cgEvent: raw))
            hit.scrollWheel(with: event)
        }
        try wheel(x: frame.minX + 65, delta: -158)
        try await Task.sleep(for: .milliseconds(200))
        let down = scroll.contentView.bounds.origin.y
        #expect(down > base + 58)
        try wheel(x: frame.maxX - 48, delta: 158)
        try await Task.sleep(for: .milliseconds(200))
        #expect(scroll.contentView.bounds.origin.y < down - 58)
        #expect(!window.isVisible && model.shelf.items.count == 8)
    }

    @Test func protectedContentHasDismissibleFeedbackEvenWithoutRows() throws {
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for count in 0...1 {
            if count == 1 {
                board.clearContents()
                try #require(board.setString("Fixture", forType: .string))
                try #require(model.shelf.capture(from: board))
            }
            let before = IslandShelfLayout(model)
            board.clearContents()
            try #require(board.setData(Data([1]), forType: .init("org.nspasteboard.ConcealedType")))
            #expect(!model.shelf.capture(from: board))
            #expect(model.shelf.message == L10n.text("Shelf.store.protected"))
            let warning = IslandShelfLayout(model)
            #expect(warning.height > before.height && warning.listHeight == before.listHeight)
            #expect(model.shelf.items.count == count)
            model.shelf.dismissMessage()
            #expect(IslandShelfLayout(model).height == before.height)
        }
    }
}
