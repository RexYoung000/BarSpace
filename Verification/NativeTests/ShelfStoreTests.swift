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

    @Test func notifyOnlyForCommittedExplicitSavesUsingTheActualItem() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore(capacity: 1)
        defer { store.shutdown() }
        let png = try image(.png)
        var ids: [UUID] = []
        func publish(_ data: Data, save: Bool, enabled: Bool = true) async throws -> ScreenshotReceipt {
            try await store.publishScreenshot(png: data, saveToShelf: save, board: board, enabled: enabled,
                didSave: { ids.append($0.id) }) { true }
        }
        let copy = try await publish(png, save: false)
        #expect(copy == .copied && ids.isEmpty)
        let first = try await publish(png, save: true)
        let id = try #require(store.items.first?.id)
        #expect(first == .saved && ids == [id])
        let second = try await publish(png, save: true)
        #expect(second == .saved && ids == [id, id])
        for enabled in [true, false] {
            let rejected = try await publish(image(.png, seed: 8), save: true, enabled: enabled)
            guard case .copiedWithWarning = rejected else { Issue.record("Expected a copy warning"); return }
        }
        #expect(ids == [id, id] && store.items.first?.id == id)
    }

    @Test func confirmedScreenshotRespectsRecordingAndPinning() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally() }
        let one = try image(.png)
        let two = try image(.png, seed: 10)
        let first = try await store.publishScreenshot(png: one, saveToShelf: false, board: board, enabled: true) { true }
        #expect(first == .copied && store.items.isEmpty && board.data(forType: .png) == one)
        store.configure(false, active: false)
        let saved = try await store.publishScreenshot(png: one, saveToShelf: true, board: board, enabled: true) { true }
        #expect(saved == .saved && store.items.count == 1 && !store.items[0].isRecent)
        store.configure(true, active: false)
        store.startRecording(on: board, interval: 0.025)
        let pinned = try await store.publishScreenshot(png: one, saveToShelf: true, board: board, enabled: true) { true }
        #expect(pinned == .saved && store.items.count == 1 && store.items[0].isRecent && store.items[0].isPinned)
        let next = try await store.publishScreenshot(png: two, saveToShelf: false, board: board, enabled: true) { true }
        #expect(next == .recorded && store.items.count == 2 && !store.items[0].isPinned)
        try await Task.sleep(for: .milliseconds(115))
        let earlier = try #require(store.items.last)
        #expect((earlier.dragWriter() as? NSPasteboardItem)?.data(forType: .png) == one)
        #expect(store.usedBytes == one.count + two.count && board.data(forType: .png) == two)
        #expect(store.copy(earlier.id, to: board))
        #expect(board.data(forType: .png) == one)
        let disabled = try await store.publishScreenshot(png: two, saveToShelf: false, board: board, enabled: false) { true }
        try await Task.sleep(for: .milliseconds(115))
        #expect(disabled == .copied && store.items.last?.id == earlier.id)
    }

    @Test func screenshotStorageFailureKeepsOldItemsAndNewCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try image(.png)
        for (enabled, bytes) in [(false, png.count * 2), (true, png.count * 2), (true, png.count - 1)] {
            let store = ShelfStore(capacity: 1, byteLimit: bytes)
            defer { store.shutdown() }
            try put("keep", on: board)
            try #require(await store.record(from: board))
            let existing = store.items.map(\.id)
            let status = try await store.publishScreenshot(png: png, saveToShelf: true, board: board, enabled: enabled) { true }
            guard case let .copiedWithWarning(reason) = status else { Issue.record("Expected a copy-only warning"); return }
            #expect(!reason.isEmpty && board.data(forType: .png) == png)
            #expect(store.items.map(\.id) == existing && !store.items[0].isPinned)
        }
    }

    @Test func screenshotCancellationAndConcurrentPublishAreSafe() async throws {
        let store = ShelfStore()
        let board = NSPasteboard.withUniqueName()
        defer { store.shutdown(); board.releaseGlobally() }
        try put("previous", on: board)
        let png = try image(.png)
        let task = Task { @MainActor in
            try await store.publishScreenshot(png: png, saveToShelf: true, board: board, enabled: true) {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        do { _ = try await task.value; Issue.record("Cancelled task published") }
        catch is CancellationError {}
        #expect(board.string(forType: .string) == "previous" && store.items.isEmpty)

        var concurrent: Task<ScreenshotReceipt, Error>?
        let first = try await store.publishScreenshot(png: png, saveToShelf: true, board: board, enabled: true) {
            if concurrent == nil {
                concurrent = Task { @MainActor in
                    try await store.publishScreenshot(png: png, saveToShelf: false, board: board, enabled: true) { true }
                }
            }
            return true
        }
        #expect(first == .saved)
        let other = try #require(concurrent)
        do { _ = try await other.value; Issue.record("Concurrent request accepted") }
        catch { #expect((error as NSError).domain == "BarSpace.ScreenshotOutput") }
        store.clear()
        store.configure(true, active: false)
        var calls = 0
        let stopped = try await store.publishScreenshot(png: png, saveToShelf: false, board: board, enabled: true) {
            calls += 1
            if calls == 2 {
                #expect(store.updateBusy)
                #expect(throws: ShelfIssue.changed) { try store.snapshotForUpdate() }
                store.configure(false, active: false)
            }
            return true
        }
        #expect(stopped == .copied && store.items.isEmpty && !store.hasContentAtRiskOnUpdate())
    }

    @Test func screenshotInvalidCancelledOrReplacedDoesNotPublish() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally() }
        try put("previous", on: board)
        let original = board.changeCount
        let png = try image(.png)
        for invalid in [Data(), Data(png.dropLast()), try image(.jpeg)] {
            do {
                _ = try await store.publishScreenshot(png: invalid, saveToShelf: true, board: board, enabled: true) { true }
                Issue.record("Invalid image accepted")
            } catch { #expect(!(error is CancellationError)) }
        }
        var checks = 0
        do {
            _ = try await store.publishScreenshot(png: png, saveToShelf: true, board: board, enabled: true) {
                checks += 1
                return checks == 1
            }
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(checks == 2 && board.changeCount == original && board.string(forType: .string) == "previous")
        checks = 0
        do {
            _ = try await store.publishScreenshot(png: png, saveToShelf: true, board: board, enabled: true) {
                checks += 1
                if checks == 2 { board.clearContents(); board.setString("newer", forType: .string) }
                return true
            }
            Issue.record("Overwrote a newer copy")
        } catch { #expect(board.string(forType: .string) == "newer") }
        #expect(store.items.isEmpty && !store.hasContentAtRiskOnUpdate())
    }

    private func image(_ format: NSBitmapImageRep.FileType, seed: Int = 0) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 6, bitsPerPixel: 24))
        let pixels = try #require(bitmap.bitmapData)
        for i in 0..<6 { pixels[i] = UInt8(i * 30 + seed) }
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

    @Test func imagesKeepTheDeclaredFormatAndDoNotFallBackToTextOnFailure() async throws {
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
            let preview = await item.thumbnail()
            #expect(preview != nil && (preview?.width ?? 0) <= 160)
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
        try withFiles(51) { urls in
            try #require(board.writeObjects(urls.map { $0 as NSURL }))
            #expect(!store.capture(from: board))
            #expect(store.items.isEmpty)
            #expect(store.message == L10n.format("Shelf.store.full", 50))
            try #require(store.acceptFiles(Array(urls.prefix(50)) + [urls[0]]))
            let full = store.items.map(\.id)
            try #require(full.count == 50)
            #expect(store.items.allSatisfy { $0.isPinned && !$0.hasBackup })
            #expect(store.usedBytes == 0)
            #expect(!store.acceptFiles([urls[50], urls[49]]))
            #expect(store.items.map(\.id) == full)
            try put("overflow", on: board)
            #expect(!store.capture(from: board))
            #expect(store.items.map(\.id) == full)
            try #require(store.acceptFiles([urls[49]]))
            #expect(store.items.first?.id == full[49] && store.message == nil)
            store.remove(full[0])
            try #require(store.capture(from: board))
            #expect(store.items.first?.title == "overflow" && store.items.count == 50)
        }
    }

    @Test func protectedMarkersOnAnotherItemBlockTheEntireCapture() async throws {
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
            let recorded = await store.record(from: board)
            #expect(!recorded)
            #expect(store.items.map(\.id) == ids && board.changeCount == generation)
            #expect(!store.capture(from: board))
            #expect(store.message == L10n.text("Shelf.store.protected"))
            #expect(store.items.map(\.id) == ids && board.changeCount == generation)
        }
        board.clearContents()
        #expect(!store.capture(from: board))
        #expect(store.message == L10n.text("Shelf.store.unsupported"))
        #expect(store.items.map(\.id) == ids)
    }

    @Test func largeTextHasNoSeparateMiBLimitAndRoundTripsExactly() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ShelfStore()
        let text = String(repeating: "a", count: 1_024 * 1_024 - 1) + "é"
        try put(text, on: board)
        try #require(store.capture(from: board))
        let item = try #require(store.items.first)
        #expect(item.isPinned && store.usedBytes == text.utf8.count)
        try put("replacement", on: board)
        try #require(store.copy(item.id, to: board))
        #expect(board.data(forType: .string) == Data(text.utf8))
    }

    @Test func textAndImagesShareTheByteBudgetAndRemovalReleasesIt() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try image(.png)
        let store = ShelfStore(byteLimit: png.count + 2)
        try put("é", on: board)
        try #require(store.capture(from: board))
        try put(String(repeating: "a", count: png.count), on: board)
        try #require(store.capture(from: board))
        let full = store.items.map(\.id)
        try #require(full.count == 2)
        try #require(store.capture(from: board))
        #expect(store.items.map(\.id) == full && store.usedBytes == png.count + 2)
        board.clearContents()
        try #require(board.setData(png, forType: .png))
        #expect(!store.capture(from: board))
        let size = ByteCountFormatter.string(fromByteCount: Int64(png.count + 2), countStyle: .file)
        #expect(store.message == L10n.format("Shelf.store.totalSize", size))
        #expect(store.items.map(\.id) == full && store.usedBytes == png.count + 2)
        store.remove(full[0])
        #expect(store.usedBytes == 2)
        try #require(store.capture(from: board))
        #expect(store.items.first?.kind == .image && store.message == nil)
        #expect(store.usedBytes == png.count + 2)
        store.clear()
        #expect(store.usedBytes == 0)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(condition())
    }

    private func record(_ text: String, on board: NSPasteboard, into store: ShelfStore) async throws {
        try put(text, on: board)
        let generation = board.changeCount
        let accepted = await store.record(from: board)
        try #require(accepted)
        #expect(board.changeCount == generation)
    }

    @Test func historyDeduplicatesByContentAndRotatesOnlyTheOldestUnpinnedItem() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore(capacity: 3)
        defer { store.shutdown(); board.releaseGlobally() }
        try put("manual", on: board)
        try #require(store.capture(from: board))
        let manual = try #require(store.items.first)
        try #require(manual.isPinned)
        try await record("same\none", on: board, into: store)
        let first = try #require(store.items.first { !$0.isPinned })
        try await record("same\ntwo", on: board, into: store)
        try #require(store.items.count == 3)
        let bytes = store.usedBytes
        try await record("same\none", on: board, into: store)
        #expect(store.items.filter(\.isRecent).first?.id == first.id)
        #expect(store.items.count == 3 && store.usedBytes == bytes)
        try await record("new", on: board, into: store)
        let history = store.items.filter(\.isRecent)
        try #require(history.count == 2)
        #expect(history[0].title == "new" && history[1].id == first.id)
        #expect(store.items.filter(\.isPinned).map(\.id) == [manual.id])
        store.togglePin(first.id)
        store.clearHistory()
        #expect(Set(store.items.map(\.id)) == Set([manual.id, first.id]))
        #expect(store.items.allSatisfy { $0.isPinned })
        store.togglePin(first.id)
        store.clearHistory()
        #expect(store.items.map(\.id) == [manual.id] && store.usedBytes == 6)
        #expect(board.string(forType: .string) == "new")
    }

    @Test func pinKeepsRecentOrderAndCountsOnePayloadAcrossBothGroups() async throws {
        let board = NSPasteboard.withUniqueName()
        let model = AppModel()
        let store = model.shelf
        defer { model.stop(); board.releaseGlobally() }
        store.chooseRecording(true)
        for item in ["first", "second", "third", "fourth"] {
            try await record(item, on: board, into: store)
        }
        let ids = store.items.map(\.id)
        let bytes = store.usedBytes
        let target = ids[1]
        store.togglePin(target)
        let layout = IslandShelfLayout(model)
        #expect(layout.group == .history && layout.entries.map(\.id) == ids)
        #expect(layout.entries[1].isPinned && layout.entries[1].isRecent)
        #expect(IslandShelfLayout(model, selection: .saved).entries.map(\.id) == [target])
        #expect(store.items.count == 4 && store.usedBytes == bytes)
        store.togglePin(target)
        #expect(store.items.filter(\.isRecent).map(\.id) == ids && !store.items[1].isPinned)
        store.togglePin(target)
        store.remove(target, from: .saved)
        #expect(store.items.filter(\.isRecent).map(\.id) == ids && !store.items[1].isPinned)
        store.togglePin(target)
        store.remove(target, from: .history)
        #expect(store.items[1].isPinned && !store.items[1].isRecent)
        try await record("third", on: board, into: store)
        #expect(store.items.first?.id == target && store.items.first?.isRecent == true)
        #expect(store.items.first?.isPinned == true && store.usedBytes == bytes)
        let visible = store.clearableIDs(historyOnly: true)
        #expect(visible.count == 4)
        #expect(store.confirmClear(historyOnly: true, ids: visible))
        #expect(store.items.map(\.id) == [target] && store.items.filter(\.isRecent).isEmpty)
        #expect(store.items.first?.isPinned == true && store.usedBytes == 5)
        try #require(store.copy(target, to: board))
        #expect(board.string(forType: .string) == "third")
    }

    @Test func pinnedRecentSurvivesRotationAndIsChargedOnce() async throws {
        let store = ShelfStore(capacity: 2, byteLimit: 6)
        let board = NSPasteboard.withUniqueName()
        defer { store.shutdown(); board.releaseGlobally() }
        try await record("abc", on: board, into: store)
        let id = try #require(store.items.first?.id)
        store.togglePin(id)
        try await record("def", on: board, into: store)
        try await record("ghi", on: board, into: store)
        #expect(store.items.filter(\.isRecent).map(\.title) == ["ghi", "abc"])
        #expect(store.items.filter(\.isPinned).map(\.id) == [id] && store.usedBytes == 6)
        store.clearHistory()
        #expect(store.items.first?.isRecent == false && store.usedBytes == 3)
    }

    @Test func byteRotationIsAtomicWhenProtectedItemsLeaveTooLittleSpace() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore(byteLimit: 8)
        defer { store.shutdown(); board.releaseGlobally() }
        try put("é", on: board)
        try #require(store.capture(from: board))
        try await record("abc", on: board, into: store)
        try await record("def", on: board, into: store)
        let full = store.items.map(\.id)
        try #require(full.count == 3 && store.usedBytes == 8)
        try put("1234567", on: board)
        let accepted = await store.record(from: board)
        #expect(!accepted)
        #expect(store.items.map(\.id) == full && store.usedBytes == 8)
        try await record("1234", on: board, into: store)
        #expect(store.items.filter(\.isPinned).map(\.title) == ["é"])
        #expect(store.items.filter(\.isRecent).map(\.title) == ["1234"])
        #expect(store.usedBytes == 6)
    }

    @Test func automaticImageBecomesOneProtectedItemWhenManuallyCaptured() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally() }
        let png = try image(.png)
        try #require(board.setData(png, forType: .png))
        let recorded = await store.record(from: board)
        try #require(recorded)
        let imageItem = try #require(store.items.first)
        #expect(imageItem.kind == .image && !imageItem.isPinned)
        try #require(store.capture(from: board))
        #expect(store.items.count == 1 && store.items.first?.isPinned == true && store.items.first?.isRecent == true)
        store.clearHistory()
        #expect(store.items.first?.isRecent == false)
        #expect(store.items.map(\.id) == [imageItem.id] && store.usedBytes == png.count)
        try #require(store.copy(imageItem.id, to: board))
        #expect(board.data(forType: .png) == png)
    }

    @Test func timerSkipsExistingAndPausedContentsAndStopsAtShutdown() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally() }
        #expect(store.recording == nil)
        try put("before", on: board)
        store.startRecording(on: board, interval: 0.025)
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.items.isEmpty)
        try put("first", on: board)
        try await waitFor { store.items.first?.title == "first" }
        let choice = store.recording
        store.stopRecording()
        #expect(store.recording == choice)
        try put("paused", on: board)
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.items.map(\.title) == ["first"])
        store.startRecording(on: board, interval: 0.025)
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.items.map(\.title) == ["first"])
        try put("next", on: board)
        try await waitFor { store.items.first?.title == "next" }
        #expect(store.items.map(\.title) == ["next", "first"])
        #expect(store.items.allSatisfy { !$0.isPinned })
        store.chooseRecording(false)
        #expect(store.recording == false)
        try put("opted out", on: board)
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.items.map(\.title) == ["next", "first"])
        store.startRecording(on: board, interval: 0.025)
        try put("resumed", on: board)
        try await waitFor { store.items.first?.title == "resumed" }
        store.shutdown()
        #expect(store.items.isEmpty && store.usedBytes == 0)
        try put("after", on: board)
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.items.isEmpty && board.string(forType: .string) == "after")
    }

    @Test func onlyTheStoresOwnCopyGenerationIsIgnored() async throws {
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally() }
        try put("fixture", on: board)
        try #require(store.capture(from: board))
        let saved = try #require(store.items.first)
        store.startRecording(on: board, interval: 0.025)
        try put("external", on: board)
        try await waitFor { store.items.contains { $0.title == "external" } }
        try #require(store.copy(saved.id, to: board))
        let generation = board.changeCount
        // Removing the source makes accidental recapture visible even with deduplication.
        store.remove(saved.id)
        try await Task.sleep(for: .milliseconds(250))
        #expect(board.changeCount == generation && board.string(forType: .string) == "fixture")
        #expect(store.items.map(\.title) == ["external"])
        try put("fixture", on: board)
        try await waitFor { store.items.first?.title == "fixture" }
        #expect(store.items.count == 2 && store.items.first?.isPinned == false)
    }

    private func fixtureFile(_ data: Data) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }

    @Test func cancellingManualBackupPreservesTheReferenceAndAllowsRetry() async throws {
        let bytes = Data(repeating: 0x41, count: 256 * 1_024)
        let url = try fixtureFile(bytes)
        let store = ShelfStore()
        defer { store.shutdown(); try? FileManager.default.removeItem(at: url) }
        try #require(store.acceptFiles([url]))
        let item = try #require(store.items.first)
        try #require(item.isPinned && !item.hasBackup && store.usedBytes == 0)
        store.saveBackup(item.id)
        try #require(store.pinningID == item.id)
        #expect((0.0...1.0).contains(store.pinProgress))
        store.cancelPin()
        try await waitFor { store.pinningID == nil }
        try await Task.sleep(for: .milliseconds(150))
        let cancelled = try #require(store.items.first)
        #expect(cancelled.id == item.id && cancelled.isPinned && !cancelled.hasBackup)
        #expect(cancelled.fileURL == item.fileURL && store.usedBytes == 0)
        #expect(cancelled.dragWriter() != nil)
        store.saveBackup(item.id)
        try await waitFor { store.pinningID == nil && store.items.first?.hasBackup == true }
        #expect(store.items.map(\.id) == [item.id] && store.usedBytes == bytes.count)
        store.remove(item.id)
        #expect(store.items.isEmpty && store.usedBytes == 0)
        let original = try Data(contentsOf: url)
        #expect(original == bytes)
    }

    @Test func cancelledHistoryPinStaysUnpinnedAndNormalUnpinReleasesTheBackup() async throws {
        let bytes = Data("cancel then retry".utf8)
        let url = try fixtureFile(bytes)
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer {
            store.shutdown()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: url)
        }
        try #require(board.writeObjects([url as NSURL]))
        let recorded = await store.record(from: board)
        try #require(recorded)
        let item = try #require(store.items.first)
        store.togglePin(item.id)
        try #require(store.pinningID == item.id)
        store.cancelPin()
        try await waitFor { store.pinningID == nil }
        let cancelled = try #require(store.items.first)
        #expect(cancelled.id == item.id && !cancelled.isPinned && !cancelled.hasBackup)
        #expect(store.usedBytes == 0)
        store.togglePin(item.id)
        try await waitFor { store.pinningID == nil && store.items.first?.hasBackup == true }
        let backup = try #require(store.items.first?.fileURL)
        try #require(backup != item.fileURL && store.usedBytes == bytes.count)
        store.togglePin(item.id)
        let reference = try #require(store.items.first)
        #expect(!reference.isPinned && !reference.hasBackup && !reference.isOrphan)
        #expect(reference.fileURL == item.fileURL && store.usedBytes == 0)
        try await waitFor { !FileManager.default.fileExists(atPath: backup.path) }
        store.clearHistory()
        #expect(store.items.isEmpty)
        let original = try Data(contentsOf: url)
        #expect(original == bytes)
    }

    @Test func unpinningAfterOriginalDeletionProtectsTheOnlyRemainingCopy() async throws {
        let bytes = Data("fixture file".utf8)
        let url = try fixtureFile(bytes)
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore(capacity: 1)
        defer {
            store.shutdown()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: url)
        }
        try #require(board.writeObjects([url as NSURL]))
        let recorded = await store.record(from: board)
        try #require(recorded)
        let item = try #require(store.items.first)
        try #require(item.kind == .file && !item.isPinned && !item.hasBackup)
        #expect(store.usedBytes == 0)
        store.togglePin(item.id)
        try await waitFor { store.pinningID == nil && store.items.first?.hasBackup == true }
        try #require(store.items.first?.isPinned == true && store.usedBytes == bytes.count)
        #expect(store.items.first?.isRecent == true && store.items.count == 1)
        try FileManager.default.removeItem(at: url)
        store.togglePin(item.id)
        let orphan = try #require(store.items.first)
        try #require(orphan.id == item.id && orphan.isOrphan && orphan.hasBackup && !orphan.isPinned)
        store.clearHistory()
        try put("would evict an ordinary history item", on: board)
        let accepted = await store.record(from: board)
        #expect(!accepted)
        #expect(store.items.map(\.id) == [item.id] && store.usedBytes == bytes.count)
        try #require(store.copy(item.id, to: board))
        let value = try #require(board.string(forType: .fileURL))
        let backup = try #require(URL(string: value))
        try #require(backup.isFileURL && (backup.host ?? "").isEmpty)
        try #require(backup.path != url.path && backup == orphan.fileURL)
        let restored = try Data(contentsOf: backup)
        #expect(restored == bytes)
        board.clearContents()
        store.shutdown()
        #expect(store.items.isEmpty && store.usedBytes == 0)
        try await waitFor { !FileManager.default.fileExists(atPath: backup.path) }
    }

    @Test func publishedFileCanStillBePastedAfterUnpinAndRemoval() async throws {
        let bytes = Data("published fixture".utf8)
        let file = try fixtureFile(bytes)
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally(); try? FileManager.default.removeItem(at: file) }
        try #require(store.acceptFiles([file]))
        let id = try #require(store.items.first?.id)
        store.saveBackup(id)
        try await waitFor { store.pinningID == nil && store.items.first?.hasBackup == true }
        let copied = await store.copyCurrent(id, to: board)
        try #require(copied)
        store.togglePin(id)
        store.remove(id)
        let path = try #require(board.string(forType: .fileURL))
        let published = try #require(URL(string: path))
        #expect(published != file && store.usedBytes == bytes.count)
        #expect(store.items.isEmpty && store.hasContentAtRiskOnUpdate())
        #expect(try Data(contentsOf: published) == bytes)
        try put("replace", on: board)
        #expect(!store.hasContentAtRiskOnUpdate())
        try #require(store.capture(from: board))
        #expect(!FileManager.default.fileExists(atPath: published.path))
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func updateRestoresMixedItemsAndOriginalBytesOnce() async throws {
        let board = NSPasteboard.withUniqueName()
        let target = ShelfStore()
        let bytes = Data(repeating: 0x42, count: 1_048_576)
        let original = try fixtureFile(bytes)
        let reference = try fixtureFile(Data("reference".utf8))
        defer {
            target.shutdown()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: reference)
        }
        let text = String(repeating: "多行\n🍎", count: 30_000)
        let png = try image(.png)
        let index: Data
        let backup: URL
        let ids: [UUID]
        weak var released: ShelfStore?
        do {
            let old = ShelfStore()
            released = old
            #expect(try old.snapshotForUpdate() == nil)
            try #require(old.acceptFiles([reference]))
            let referenceIndex = try #require(try old.snapshotForUpdate())
            try await record(text, on: board, into: old)
            let textID = try #require(old.items.first?.id)
            let history = try #require(try old.snapshotForUpdate())
            #expect(history != referenceIndex)
            old.togglePin(textID)
            #expect(try old.snapshotForUpdate() != history)
            board.clearContents()
            try #require(board.setData(png, forType: .png))
            try #require(await old.record(from: board))
            try #require(old.acceptFiles([original]))
            let id = try #require(old.items.first?.id)
            old.saveBackup(id)
            #expect(old.updateBusy)
            #expect(throws: ShelfIssue.changed) { try old.snapshotForUpdate() }
            try await waitFor { !old.updateBusy && old.items.first?.hasBackup == true }
            backup = try #require(old.items.first?.fileURL)
            try FileManager.default.removeItem(at: original)
            old.togglePin(id)
            try #require(old.copy(id, to: board))
            ids = old.items.map(\.id)
            index = try #require(try old.snapshotForUpdate())
            #expect(index.count < 16_384)
            #expect(try old.snapshotForUpdate() == index)
            #expect(throws: ShelfIssue.storage) { try target.restoreAfterUpdate(index) }
            #expect(target.items.isEmpty && old.items.map(\.id) == ids)
            old.relinquishForUpdate()
            old.shutdown()
            old.shutdown()
        }
        #expect(released == nil)
        let directory = backup.deletingLastPathComponent().deletingLastPathComponent()
        let session = try #require(UUID(uuidString: directory.lastPathComponent))
        try ShelfStorage.reap(only: session, now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 181_000_000_000)
        #expect(try Data(contentsOf: backup) == bytes)
        try target.restoreAfterUpdate(index)
        #expect(throws: ShelfIssue.storage) { try target.restoreAfterUpdate(index) }
        #expect(throws: ShelfIssue.storage) { try ShelfStore().restoreAfterUpdate(index) }
        try ShelfStorage.reap(only: session, now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 600_000_000_000)
        try #require(target.items.map(\.id) == ids)
        #expect(try target.snapshotForUpdate() == index)
        #expect(target.items[0].isOrphan && target.items[0].fileURL == backup)
        #expect(target.items[1].isRecent && !target.items[1].isPinned)
        #expect(target.items[2].isRecent && target.items[2].isPinned)
        #expect(target.items[3].isPinned && !target.items[3].hasBackup)
        #expect(target.usedBytes == bytes.count + png.count + text.utf8.count)
        #expect((target.items[1].dragWriter() as? NSPasteboardItem)?.data(forType: .png) == png)
        #expect(await target.copyCurrent(ids[2], to: board))
        #expect(board.data(forType: .string) == Data(text.utf8))
        #expect(target.copy(ids[0], to: board))
        #expect(try Data(contentsOf: backup) == bytes)
        target.shutdown()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(try Data(contentsOf: reference) == Data("reference".utf8))
    }

    @Test func updatePreservesOnlyPublishedDependencyUntilReplacement() async throws {
        let source = ShelfStore()
        let target = ShelfStore()
        let board = NSPasteboard.withUniqueName()
        let bytes = Data("published only".utf8)
        let original = try fixtureFile(bytes)
        defer {
            source.shutdown()
            target.shutdown()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: original)
        }
        try #require(source.acceptFiles([original]))
        let id = try #require(source.items.first?.id)
        source.saveBackup(id)
        try await waitFor { source.items.first?.hasBackup == true }
        let backup = try #require(source.items.first?.fileURL)
        try #require(source.copy(id, to: board))
        source.remove(id)
        try #require(source.items.isEmpty)
        let index = try #require(try source.snapshotForUpdate())
        source.relinquishForUpdate()
        try target.restoreAfterUpdate(index)
        source.shutdown()
        #expect(target.items.isEmpty && target.usedBytes == bytes.count)
        #expect(try Data(contentsOf: backup) == bytes)
        try put("replaced", on: board)
        #expect(try target.snapshotForUpdate() == nil)
        #expect(!FileManager.default.fileExists(atPath: backup.path))
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test func updateRejectsTamperingAndExpiredUnclaimedSessionsAreReaped() async throws {
        let original = try fixtureFile(Data("protected".utf8))
        let source = ShelfStore()
        let target = ShelfStore()
        defer {
            source.shutdown()
            target.shutdown()
            try? FileManager.default.removeItem(at: original)
        }
        try #require(source.acceptFiles([original]))
        let id = try #require(source.items.first?.id)
        source.saveBackup(id)
        try await waitFor { source.items.first?.hasBackup == true }
        let backup = try #require(source.items.first?.fileURL)
        let directory = backup.deletingLastPathComponent().deletingLastPathComponent()
        let session = try #require(UUID(uuidString: directory.lastPathComponent))
        let index = try #require(try source.snapshotForUpdate())
        source.relinquishForUpdate()
        var fields = try #require(try PropertyListSerialization.propertyList(from: index, format: nil) as? [String: Any])
        fields["extra"] = "tampered"
        let invalid = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        #expect(throws: ShelfIssue.storage) { try target.restoreAfterUpdate(invalid) }
        #expect(throws: ShelfIssue.storage) { try ShelfStore(byteLimit: 1).restoreAfterUpdate(index) }
        let outside = try #require(ShelfItem.FileReference(original))
        #expect(throws: ShelfIssue.storage) { try ShelfStorage.validate(outside, in: directory) }
        try FileManager.default.removeItem(at: backup)
        try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: original)
        #expect(throws: ShelfIssue.storage) { try target.restoreAfterUpdate(index) }
        #expect(target.items.isEmpty && FileManager.default.fileExists(atPath: backup.path))
        try ShelfStorage.reap(only: session, now: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 300_000_000_000)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(try Data(contentsOf: original) == Data("protected".utf8))
    }

    @Test func cancelledUpdateKeepsOldOwnerUntilNormalExit() async throws {
        let bytes = Data("cancelled update".utf8)
        let file = try fixtureFile(bytes)
        let source = ShelfStore()
        defer { source.shutdown(); try? FileManager.default.removeItem(at: file) }
        try #require(source.acceptFiles([file]))
        let id = try #require(source.items.first?.id)
        source.saveBackup(id)
        try await waitFor { source.items.first?.hasBackup == true }
        let backup = try #require(source.items.first?.fileURL)
        let directory = backup.deletingLastPathComponent().deletingLastPathComponent()
        let index = try #require(try source.snapshotForUpdate())
        #expect(source.items.first?.dragWriter() != nil)
        #expect(try Data(contentsOf: backup) == bytes)
        source.shutdown()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(throws: ShelfIssue.storage) { try ShelfStore().restoreAfterUpdate(index) }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func updateKeepsExpiredReferenceUnavailable() throws {
        try withFiles(2) { urls in
            let source = ShelfStore()
            let target = ShelfStore()
            defer { source.shutdown(); target.shutdown() }
            try #require(source.acceptFiles([urls[0]]))
            let index = try #require(try source.snapshotForUpdate())
            source.relinquishForUpdate()
            try FileManager.default.removeItem(at: urls[0])
            try FileManager.default.moveItem(at: urls[1], to: urls[0])
            try target.restoreAfterUpdate(index)
            let item = try #require(target.items.first)
            #expect(item.dragWriter() == nil)
            target.remove(item.id)
            #expect(try Data(contentsOf: urls[0]) == Data("fixture".utf8))
        }
    }

    @Test func updateRejectsRedirectedFolderEvenWithMatchingFileIdentity() async throws {
        let bytes = Data("unchanged inode".utf8)
        let file = try fixtureFile(bytes)
        let source = ShelfStore()
        let target = ShelfStore()
        let moved = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            source.shutdown()
            target.shutdown()
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: moved)
        }
        try #require(source.acceptFiles([file]))
        let id = try #require(source.items.first?.id)
        source.saveBackup(id)
        try await waitFor { source.items.first?.hasBackup == true }
        let backup = try #require(source.items.first?.fileURL)
        let folder = backup.deletingLastPathComponent()
        let index = try #require(try source.snapshotForUpdate())
        source.relinquishForUpdate()
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        #expect(throws: ShelfIssue.storage) { try target.restoreAfterUpdate(index) }
        #expect(try Data(contentsOf: moved.appendingPathComponent(backup.lastPathComponent)) == bytes)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        try target.restoreAfterUpdate(index)
        #expect(try Data(contentsOf: backup) == bytes)
        target.relinquishForUpdate()
        #expect(throws: ShelfIssue.storage) { try ShelfStore().restoreAfterUpdate(index) }
        let directory = folder.deletingLastPathComponent()
        let session = try #require(UUID(uuidString: directory.lastPathComponent))
        try ShelfStorage.reap(only: session)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func updateCannotClaimLeaseFromPreviousBoot() throws {
        let storage = try ShelfStorage()
        let session = try storage.identify()
        let data = Data("synthetic index".utf8)
        try storage.prepareForUpdate(data)
        let path = storage.directory.path
        let key = "app.barspace.mac.clipboard-update"
        var bytes = Data(count: 512)
        let count = bytes.withUnsafeMutableBytes { getxattr(path, key, $0.baseAddress, $0.count, 0, 0) }
        try #require(count > 0)
        let fields = try PropertyListSerialization.propertyList(from: bytes.prefix(count), format: nil)
        var lease = try #require(fields as? [String: Any])
        lease["boot"] = UUID().uuidString
        let modified = try PropertyListSerialization.data(fromPropertyList: lease, format: .binary, options: 0)
        let result = modified.withUnsafeBytes { setxattr(path, key, $0.baseAddress, $0.count, 0, 0) }
        try #require(result == 0)
        storage.relinquish()
        #expect(throws: ShelfIssue.storage) {
            _ = try ShelfStorage(claiming: session, index: data) { _ in Issue.record("Unexpected claim") }
        }
        try ShelfStorage.reap(only: session.id)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func clipboardDecisionNeedsBothPreferenceAndConsent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = PreferencesRepository(directory: directory)
        func launch() -> AppModel {
            AppModel(sharing: SharingService(testing: true), verificationStorage: repo)
        }
        let first = launch()
        #expect(first.shelf.recording == nil && !repo.hasClipboardConsent)
        first.shelf.chooseRecording(true)
        first.stop()
        #expect(try repo.load().clipboardRecording == true && repo.hasClipboardConsent)
        let second = launch()
        #expect(second.shelf.recording == true)
        second.shelf.chooseRecording(false)
        second.stop()
        #expect(try repo.load().clipboardRecording == false && !repo.hasClipboardConsent)
        var stale = try repo.load()
        stale.clipboardRecording = true
        try repo.save(stale)
        let last = launch()
        defer { last.stop() }
        #expect(last.shelf.recording == false)
    }

    @Test func failedPauseRemainsVisibleUntilRetried() async throws {
        let store = ShelfStore()
        let board = NSPasteboard.withUniqueName()
        defer { store.shutdown(); board.releaseGlobally() }
        store.startRecording(on: board, interval: 0.025)
        store.onChoice = { _ in false }
        store.chooseRecording(false)
        store.dismissMessage()
        try put("must not record", on: board)
        try await Task.sleep(for: .milliseconds(140))
        #expect(store.items.isEmpty && store.failedChoice == false)
        #expect(store.message == L10n.text("Shelf.pauseFailed"))
        try #require(store.capture(from: board))
        let pinned = store.items.map(\.id)
        try await record("new history", on: board, into: store)
        let stale = store.clearableIDs(historyOnly: true)
        try await record("another item", on: board, into: store)
        #expect(!store.confirmClear(historyOnly: true, ids: stale))
        let valid = store.clearableIDs(historyOnly: true)
        #expect(valid.count == 2 && store.confirmClear(historyOnly: true, ids: valid))
        #expect(store.items.map(\.id) == pinned && store.failedChoice == false)
        #expect(store.confirmClear(historyOnly: false, ids: pinned))
        try put("still paused", on: board)
        try await Task.sleep(for: .milliseconds(160))
        #expect(store.items.isEmpty && store.message == L10n.text("Shelf.pauseFailed"))
        store.onChoice = { _ in true }
        store.chooseRecording(false)
        #expect(store.message == nil && store.failedChoice == nil)
    }

    @Test func privateShareOutputDoesNotEnterHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("BarSpace/Transfers/Items/fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("fixture.zip")
        try Data("fixture".utf8).write(to: file)
        let board = NSPasteboard.withUniqueName()
        let store = ShelfStore()
        defer { store.shutdown(); board.releaseGlobally() }
        try #require(board.writeObjects([file as NSURL]))
        let ok = await store.record(from: board)
        #expect(!ok && store.items.isEmpty)
    }
}
