import AppKit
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

    @Test func rowsGrowDownwardThenScrollAndRespectVisibility() throws {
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
            if index <= 4 { #expect(next.height > previous.height) }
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
        #expect(frame().height < previous.height)
        model.enabled(.shelf).wrappedValue = false
        #expect(frame() == empty && model.shelf.items.isEmpty)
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
