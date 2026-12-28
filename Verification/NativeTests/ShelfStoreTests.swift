import AppKit
import BarSpaceCore
import Testing

@Suite("复制存放栏", .serialized)
@MainActor struct ShelfStoreTests {
    @Test func replacementAtTheSamePathIsNotTheSavedFile() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        try withFiles(2) { urls in
            try #require(store.acceptFiles([urls[0]]))
            let item = try #require(store.items.first)
            try put("keep", on: board)
            let generation = board.changeCount
            try FileManager.default.removeItem(at: urls[0])
            try FileManager.default.moveItem(at: urls[1], to: urls[0])
            #expect(item.dragWriter() == nil)
            #expect(!store.copy(item.id, to: board))
            #expect(board.changeCount == generation && board.string(forType: .string) == "keep")
            #expect(FileManager.default.fileExists(atPath: urls[0].path))
        }
    }

    @Test func fileDropRejectsMixedTypesAndPreservesExistingShelf() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        try withFiles(2) { urls in
            try #require(store.acceptFiles([urls[0]]))
            let other = NSPasteboardItem()
            try #require(other.setString("keep", forType: .string))
            let batch: [any NSPasteboardWriting] = [urls[1] as NSURL, other]
            try #require(board.writeObjects(batch))
            let generation = board.changeCount
            #expect(!store.capture(from: board, filesOnly: true))
            #expect(store.message == L10n.text("Shelf.filesOnly"))
            #expect(store.items.map(\.title) == [urls[0].lastPathComponent])
            #expect(board.changeCount == generation)
            board.clearContents()
            try #require(board.writeObjects([urls[1] as NSURL]))
            #expect(store.capture(from: board, filesOnly: true))
            #expect(store.items.map(\.title) == [urls[1].lastPathComponent, urls[0].lastPathComponent])
        }
    }

    @Test func fileDropTakesPriorityOverPowerNotificationAndItsTimeout() {
        let state = IslandPresentation()
        state.phase = .notice(.powerConnected(70))
        #expect(state.acceptsNotice)
        state.beginFileOffer()
        #expect(state.dropActive && !state.acceptsNotice)
        #expect(state.phase == .resting)
        state.dropActive = false
        #expect(state.acceptsNotice && state.phase != .notice(.powerConnected(70)))
        for phase in [IslandPhase.pinned, .open] {
            state.phase = phase
            state.beginFileOffer()
            #expect(state.phase == phase && state.dropActive && !state.acceptsNotice)
            state.dropActive = false
            #expect(!state.acceptsNotice)
        }
    }

    @Test func onlyAnEnabledShelfStaysOpenWhenStartingADragElsewhere() throws {
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        let panel = PanelController(model)
        for route: PanelRoute in [.overview, .detail(.battery), .detail(.wipe), .detail(.shelf)] {
            model.panel = route
            #expect(panel.staysForFileDrop == (route == .detail(.shelf)))
        }
        model.enabled(.shelf).wrappedValue = false
        #expect(!panel.staysForFileDrop)
    }

    private func withFiles(_ count: Int, body: ([URL]) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = (0..<count).map { root.appendingPathComponent("样例 #\($0).txt") }
        for url in urls { try Data("fixture".utf8).write(to: url) }
        try body(urls)
    }

    private func put(_ text: String, on board: NSPasteboard) throws {
        board.clearContents()
        try #require(board.setString(text, forType: .string))
    }

    private func image(_ format: NSBitmapImageRep.FileType) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 6, bitsPerPixel: 24))
        let pixels = try #require(bitmap.bitmapData)
        for i in 0..<6 { pixels[i] = UInt8(i * 30) }
        return try #require(bitmap.representation(using: format, properties: [:]))
    }

    @Test func textKeepsOriginalBytesAndIdentityAcrossCopyAndDrag() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        #expect(store.items.isEmpty && store.message == nil)
        let text = "  第一行  \r\n第二行🙂\n"
        try put(text, on: board)
        let generation = board.changeCount
        try #require(store.capture(from: board))
        #expect(board.changeCount == generation)
        let first = try #require(store.items.first)
        #expect(first.kind == .text && first.fileURL == nil)
        #expect(first.title == "第一行")
        try put("  第一行  \r\n另一行", on: board)
        try #require(store.capture(from: board))
        #expect(store.items.count == 2)
        #expect(store.items.first?.id != first.id)
        try #require(store.copy(first.id, to: board))
        #expect(board.string(forType: .string) == text)
        try #require(store.capture(from: board))
        #expect(store.items.count == 2 && store.items.first?.id == first.id)
        board.clearContents()
        let writer = try #require(first.dragWriter())
        try #require(board.writeObjects([writer]))
        #expect(board.string(forType: .string) == text)
        store.remove(first.id)
        let afterDrag = board.changeCount
        #expect(!store.copy(first.id, to: board))
        #expect(store.message == L10n.text("Shelf.store.missing"))
        #expect(board.changeCount == afterDrag)
        store.dismissMessage()
        #expect(store.message == nil && store.items.count == 1)
        store.clear()
        #expect(store.items.isEmpty && board.string(forType: .string) == text)
    }

    @Test func imagesKeepTheDeclaredFormatAndDoNotFallBackToTextOnFailure() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        let formats: [(NSBitmapImageRep.FileType, NSPasteboard.PasteboardType)] = [
            (.png, .png), (.tiff, .tiff), (.jpeg, .init("public.jpeg"))
        ]
        for (format, type) in formats {
            let data = try image(format)
            board.clearContents()
            try #require(board.setData(data, forType: type))
            try #require(store.capture(from: board))
            let item = try #require(store.items.first)
            #expect(item.kind == .image && item.fileURL == nil)
            #expect(item.title == L10n.format("Shelf.store.image", 2, 1))
            try put("replacement", on: board)
            try #require(store.copy(item.id, to: board))
            #expect(board.data(forType: type) == data)
            let ids = store.items.map(\.id)
            try #require(store.capture(from: board))
            #expect(store.items.map(\.id) == ids)
            board.clearContents()
            let writer = try #require(item.dragWriter())
            try #require(board.writeObjects([writer]))
            #expect(board.data(forType: type) == data)
        }
        let before = store.items.map(\.id)
        let broken = NSPasteboardItem()
        try #require(broken.setData(Data([1, 2, 3]), forType: .png))
        try #require(broken.setString("fallback", forType: .string))
        board.clearContents()
        try #require(board.writeObjects([broken]))
        #expect(!store.capture(from: board))
        #expect(store.message == L10n.text("Shelf.store.imageData"))
        #expect(store.items.map(\.id) == before)
    }

    @Test func filesRetainInputOrderAndOnlyTheirReferences() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        try withFiles(3) { urls in
            try #require(board.writeObjects(urls.map { $0 as NSURL }))
            try #require(store.capture(from: board))
            #expect(store.items.map(\.title) == urls.map(\.lastPathComponent))
            let ids = store.items.map(\.id)
            try #require(ids.count == 3)
            try #require(store.acceptFiles([urls[2], urls[0], urls[2]]))
            #expect(store.items.map(\.id) == [ids[2], ids[0], ids[1]])
            let item = try #require(store.items.first)
            #expect(item.kind == .file && item.fileURL?.lastPathComponent == urls[2].lastPathComponent)
            try #require(store.copy(item.id, to: board))
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            let copied = board.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
            let file = try #require(item.fileURL)
            #expect(copied == [file])
            board.clearContents()
            let writer = try #require(item.dragWriter())
            try #require(board.writeObjects([writer]))
            let dragged = board.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
            #expect(dragged == copied)
            store.remove(item.id)
            store.clear()
            for url in urls {
                let bytes = try Data(contentsOf: url)
                #expect(bytes == Data("fixture".utf8))
            }
        }
    }

    @Test func invalidAndExpiredFilesLeaveBothDestinationsIntact() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        try withFiles(2) { urls in
            try #require(store.acceptFiles([urls[0]]))
            let original = try #require(store.items.first)
            let hosted = urls[0].absoluteString.replacingOccurrences(of: "file://", with: "file://example.invalid")
            for value in ["https://example.invalid/test", hosted] {
                let remote = try #require(URL(string: value))
                #expect(!store.acceptFiles([remote, urls[1]]))
                let bad = NSPasteboardItem()
                try #require(bad.setString(value, forType: .fileURL))
                try #require(bad.setString("fallback", forType: .string))
                board.clearContents()
                let batch: [any NSPasteboardWriting] = [bad, urls[1] as NSURL]
                try #require(board.writeObjects(batch))
                let generation = board.changeCount
                #expect(!store.capture(from: board))
                #expect(board.changeCount == generation)
                #expect(store.items.map(\.id) == [original.id])
                #expect(store.message == L10n.text("Shelf.store.file"))
            }
            try FileManager.default.removeItem(at: urls[0])
            try put("keep", on: board)
            let generation = board.changeCount
            #expect(!store.copy(original.id, to: board))
            #expect(store.message == L10n.text("Shelf.store.file"))
            store.dismissMessage()
            #expect(original.dragWriter() == nil)
            #expect(store.message == L10n.text("Shelf.store.file"))
            #expect(board.changeCount == generation && board.string(forType: .string) == "keep")
            #expect(!store.acceptFiles(urls))
            #expect(store.items.map(\.id) == [original.id])
        }
    }

    @Test func capacityCountsUniqueItemsAndRejectsWholeBatches() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        try withFiles(21) { urls in
            try #require(board.writeObjects(urls.map { $0 as NSURL }))
            #expect(!store.capture(from: board))
            #expect(store.items.isEmpty)
            #expect(store.message == L10n.format("Shelf.store.full", 20))
            try #require(store.acceptFiles(Array(urls.prefix(20)) + [urls[0]]))
            let full = store.items.map(\.id)
            try #require(full.count == 20)
            #expect(!store.acceptFiles([urls[20], urls[19]]))
            #expect(store.items.map(\.id) == full)
            try put("overflow", on: board)
            #expect(!store.capture(from: board))
            #expect(store.items.map(\.id) == full)
            try #require(store.acceptFiles([urls[19]]))
            #expect(store.items.first?.id == full[19] && store.message == nil)
            store.remove(full[0])
            try #require(store.capture(from: board))
            #expect(store.items.first?.title == "overflow" && store.items.count == 20)
        }
    }

    @Test func protectedMarkersOnAnotherItemBlockTheEntireCapture() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        try put("keep", on: board)
        try #require(store.capture(from: board))
        let ids = store.items.map(\.id)
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.ConfidentialType", "com.agilebits.onepassword"] {
            let marked = NSPasteboardItem()
            try #require(marked.setString("fixture", forType: .string))
            try #require(marked.setData(Data([1]), forType: .init(marker)))
            board.clearContents()
            let batch: [any NSPasteboardWriting] = ["other" as NSString, marked]
            try #require(board.writeObjects(batch))
            let generation = board.changeCount
            #expect(!store.capture(from: board))
            #expect(store.message == L10n.text("Shelf.store.protected"))
            #expect(store.items.map(\.id) == ids && board.changeCount == generation)
        }
        board.clearContents()
        #expect(!store.capture(from: board))
        #expect(store.message == L10n.text("Shelf.store.unsupported"))
        #expect(store.items.map(\.id) == ids)
    }

    @Test func textAndImagesShareTheByteBudgetAndRemovalReleasesIt() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        let block = String(repeating: "a", count: 1_024 * 1_024 - 1)
        try put(block + "é", on: board)
        #expect(!store.capture(from: board))
        #expect(store.message == L10n.format("Shelf.store.textSize", 1))
        for digit in "0123456789abcdef" {
            try put(block + String(digit), on: board)
            try #require(store.capture(from: board))
        }
        let full = store.items.map(\.id)
        try #require(full.count == 16)
        try #require(store.capture(from: board))
        #expect(store.items.map(\.id) == full)
        let png = try image(.png)
        board.clearContents()
        try #require(board.setData(png, forType: .png))
        #expect(!store.capture(from: board))
        #expect(store.message == L10n.format("Shelf.store.totalSize", 16))
        #expect(store.items.map(\.id) == full)
        store.remove(full[0])
        try #require(store.capture(from: board))
        #expect(store.items.first?.kind == .image && store.message == nil)
    }
}
