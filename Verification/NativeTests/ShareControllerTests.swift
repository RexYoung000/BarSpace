import AppKit
import BarSpaceCore
import BarSpaceTransfer
import Testing
import UniformTypeIdentifiers

/// Runs the same ShareViewController source as the embedded extension. Only the
/// host context is supplied by the test, with a disposable pasteboard and data.
@Suite("分享扩展控制器", .serialized)
@MainActor struct ShareControllerTests {
    private final class ResultBox {
        var completions = 0
        var failures = 0
        var operations = 0
    }
    private func fixture(_ run: @MainActor (ShareViewController, TransferStore, NSPasteboard, ResultBox) async throws -> Void) async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        let store = try TransferStore(root: directory)
        clipboard.clearContents()
        try #require(clipboard.setString("before", forType: .string))
        let box = ResultBox()
        let controller = ShareViewController()
        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(object: "测试消息" as NSString)]
        controller.request = ShareRequest(items: [item], pasteboard: clipboard, store: {
            box.operations += 1
            return store
        }, finish: { error in
            box.completions += 1
            if error != nil { box.failures += 1 }
        })
        try await run(controller, store, clipboard, box)
    }
    private func wait(_ condition: () -> Bool) async throws {
        let expires = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < expires { try await Task.sleep(for: .milliseconds(12)) }
        try #require(condition())
    }

    @Test func silentSuccessfulShareFinishesOnce() async throws {
        try await fixture { controller, store, clipboard, box in
            _ = controller.view
            controller.viewWillAppear()
            try await self.wait { box.completions == 1 }
            controller.viewWillAppear()
            #expect(box.failures == 0 && box.operations == 1)
            #expect(controller.preferredContentSize == .zero)
            #expect(controller.view.subviews.isEmpty)
            #expect(controller.request == nil)
            let pasted = try #require(clipboard.readObjects(forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL])
            #expect(pasted.count == 1)
            #expect(pasted.first?.pathExtension == "zip")
            #expect(store.lastEvent()?.succeeded == true)
        }
    }

    @Test func retryKeepsInputAndHasNoSecondPublication() async throws {
        try await fixture { controller, store, clipboard, box in
            let initial = try #require(controller.request)
            controller.request = ShareRequest(items: initial.items, pasteboard: clipboard, store: {
                box.operations += 1
                if box.operations == 1 { throw TransferError.storageBusy }
                return store
            }, finish: initial.finish)
            _ = controller.view
            try await self.wait { !controller.view.subviews.isEmpty }
            #expect(box.completions == 0)
            #expect(clipboard.string(forType: .string) == "before")
            let buttons = controller.view.collectButtons()
            let retry = try #require(buttons.first { $0.title == expectedLabel("重试", "Retry") })
            controller.view.layoutSubtreeIfNeeded()
            #expect(controller.preferredContentSize.height <= 180)
            retry.performClick(nil)
            try await self.wait { box.completions == 1 }
            #expect(box.failures == 0 && box.operations == 2)
            #expect(clipboard.types?.contains(.fileURL) == true)
            let summary = try store.maintain(currentChange: clipboard.changeCount)
            #expect(summary.count == 1)
        }
    }

    @Test func oldRetryCannotOverwriteNewCopy() async throws {
        try await fixture { controller, store, clipboard, box in
            let initial = try #require(controller.request)
            controller.request = ShareRequest(items: initial.items, pasteboard: clipboard, store: {
                box.operations += 1
                if box.operations == 1 { throw TransferError.storageBusy }
                return store
            }, finish: initial.finish)
            _ = controller.view
            try await self.wait { !controller.view.subviews.isEmpty }
            clipboard.clearContents()
            try #require(clipboard.setString("之后复制的内容", forType: .string))
            let version = clipboard.changeCount
            let retry = try #require(controller.view.collectButtons().first { $0.title == expectedLabel("重试", "Retry") })
            retry.performClick(nil)
            try await self.wait { box.completions == 1 }
            #expect(box.failures == 1 && box.operations == 2)
            #expect(clipboard.string(forType: .string) == "之后复制的内容")
            #expect(clipboard.changeCount == version)
            #expect(try !store.hasPublishedItems())
        }
    }

    @Test func oldRetryCannotReorderPendingShares() async throws {
        try await fixture { controller, store, clipboard, box in
            let initial = try #require(controller.request)
            controller.request = ShareRequest(items: initial.items, pasteboard: clipboard, store: {
                box.operations += 1
                if box.operations == 1 { throw TransferError.storageBusy }
                return store
            }, finish: initial.finish)
            _ = controller.view
            try await self.wait { !controller.view.subviews.isEmpty }
            let newer = try store.begin(clipboardChange: clipboard.changeCount)
            let retry = try #require(controller.view.collectButtons().first { $0.title == expectedLabel("重试", "Retry") })
            retry.performClick(nil)
            try await self.wait { box.completions == 1 }
            #expect(box.failures == 1)
            #expect(clipboard.string(forType: .string) == "before")
            let next = try store.prepare(newer, files: [newer.stage(data: Data([2]), name: "新的.bin")])
            let receipt = try store.commit(next, currentChange: { clipboard.changeCount }, publish: { _ in 11 })
            #expect(FileManager.default.fileExists(atPath: receipt.path))
            #expect(store.lastEvent()?.id == newer.id)
        }
    }

    @Test func cancelWhileRecoverable() async throws {
        try await fixture { controller, _, clipboard, box in
            let initial = try #require(controller.request)
            controller.request = ShareRequest(items: initial.items, pasteboard: clipboard,
                                              store: { throw TransferError.insufficientSpace }, finish: initial.finish)
            _ = controller.view
            try await self.wait { !controller.view.subviews.isEmpty }
            let cancel = try #require(controller.view.collectButtons().first { $0.title == expectedLabel("取消", "Cancel") })
            cancel.performClick(nil)
            controller.viewWillAppear()
            #expect(box.completions == 1 && box.failures == 1)
            #expect(clipboard.string(forType: .string) == "before")
        }
    }

    @Test func pluginControlsShareAndReceivesItsReceipt() async throws {
        try await fixture { controller, store, clipboard, box in
            let service = SharingService(verificationStore: store, board: clipboard)
            let model = AppModel(sharingService: service)
            defer { model.stop() }
            try #require(model.testing)
            try await self.wait { service.summary != nil }
            #expect(service.summary?.count == 0)
            model.change { $0.retention = .threeDays }
            #expect(try store.options().retentionHours == 72)
            var notices = [String]()
            service.onNotice = { info in notices.append(info.title) }
            _ = controller.view
            try await self.wait { box.completions == 1 && service.summary?.count == 1 }
            #expect(service.issue == nil)
            #expect(service.summary?.protectedCount == 1)
            #expect(notices == [expectedLabel("已复制聊天压缩包", "Chat ZIP Copied")])
            model.change { $0.setEnabled(.wechat, false) }
            #expect(!model.prefs.isEnabled(.wechat))
            #expect(try !store.options().enabled)
            #expect(throws: TransferError.disabled) { try store.begin(clipboardChange: clipboard.changeCount) }
            model.change { $0.setEnabled(.wechat, true) }
            #expect(try store.options().enabled)
            #expect(try store.options().retentionHours == 72)
            #expect(clipboard.types?.contains(.fileURL) == true)
        }
    }

    @Test func busyStoreReconnectsWithoutOverridingExtensionOptOut() async throws {
        try await fixture { _, store, clipboard, _ in
            let expected = TransferOptions(enabled: false, retentionHours: 72)
            try store.configure(expected)
            let lock = store.root.appendingPathComponent("publication.lock")
            let fd = Darwin.open(lock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            try #require(fd >= 0)
            defer { Darwin.close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            let service = SharingService(verificationStore: store, board: clipboard)
            let before = clipboard.changeCount
            let model = AppModel(sharingService: service)
            defer { model.stop() }
            #expect(!service.connected && service.issue != nil)
            model.change { $0.gap = 7 }
            try #require(flock(fd, LOCK_UN) == 0)
            model.reconnectSharing()
            #expect(service.connected && service.issue == nil)
            #expect(model.status(.wechat) == .off && model.prefs.retention == .threeDays)
            #expect(model.prefs.gap == 7)
            try await self.wait { service.summary?.count == 0 }
            #expect(try store.options() == expected)
            #expect(clipboard.changeCount == before)
        }
    }

    @Test func hostPersistsLastEditAndExplicitlyRecoversCorruptPreferences() async throws {
        try await fixture { _, store, board, _ in
            let fm = FileManager.default
            let temporary = store.root.appendingPathComponent("HostFixture")
            let disk = PreferencesRepository(directory: temporary)
            @MainActor func createModel() -> AppModel {
                AppModel(sharing: SharingService(verificationStore: store, board: board), verificationStorage: disk)
            }
            let first = createModel()
            try #require(first.testing)
            #expect(!fm.fileExists(atPath: disk.url.path))
            for n in 1...70 {
                first.change { $0.gap = 1 + n % 9 }
            }
            first.change { prefs in
                prefs.pair(.network, .disk)
                prefs.lines[.disk]?.field = .diskWrite
                prefs.singles[.battery]?.dial.inner = .field(.health)
                prefs.setEnabled(.cpu, false)
                prefs.island.left = .init(.battery, field: .level)
                prefs.wipeDuration = .minuteAndHalf
            }
            try await self.wait { fm.fileExists(atPath: disk.url.path) }
            #expect(try disk.load() == first.prefs)
            first.change { $0.gap = 4 }
            first.stop()
            let saved = try disk.load()
            #expect(saved == first.prefs && saved.gap == 4)
            try store.configure(.init(enabled: false, retentionHours: 168))
            let second = createModel()
            var reconciled = saved
            reconciled.setEnabled(.wechat, false)
            reconciled.retention = .week
            #expect(second.prefs == reconciled)
            #expect(second.prefs.paired(.disk) && second.prefs.line(.disk).field == .diskWrite)
            #expect(!second.prefs.paired(.memory) && !second.prefs.isEnabled(.cpu))
            second.stop()
            let broken = Data([0xBA, 0x52, 0xDE])
            try broken.write(to: disk.url, options: .atomic)
            let recovered = createModel()
            defer { recovered.stop() }
            try #require(recovered.recoveryRequired)
            recovered.change { $0.gap = 6 }
            recovered.flush()
            #expect(try Data(contentsOf: disk.url) == broken)
            recovered.recover()
            #expect(!recovered.recoveryRequired)
            #expect(try disk.load() == recovered.prefs)
            let backups = try fm.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "backup" }
            try #require(backups.count == 1)
            #expect(try Data(contentsOf: backups[0]) == broken)
            #expect(try !store.options().enabled)
            #expect(board.string(forType: .string) == "before")
        }
    }

    @Test func briefMaintenanceDoesNotShowRetryOrLoseTheShare() async throws {
        try await fixture { controller, store, board, box in
            _ = try store.options()
            let lock = store.root.appendingPathComponent("publication.lock")
            let fd = Darwin.open(lock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            try #require(fd >= 0)
            defer { Darwin.close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            let generation = board.changeCount
            let boardName = board.name.rawValue
            let request = try #require(controller.request)
            // The maintenance owner is a different process in production. SwiftUI
            // layout tests can block this suite's main actor for longer than the
            // entire 600 ms retry budget. Release independently, timed from the
            // actual first attempt, and check the named board before releasing.
            var maintenance: Task<(Int, Int32), Error>?
            controller.request = ShareRequest(items: request.items, pasteboard: board, store: {
                let result = try request.store()
                if maintenance == nil {
                    maintenance = Task.detached(priority: .userInitiated) {
                        try await Task.sleep(for: .milliseconds(110))
                        let observed = NSPasteboard(name: .init(boardName)).changeCount
                        return (observed, flock(fd, LOCK_UN))
                    }
                }
                return result
            }, finish: request.finish)
            _ = controller.view
            try await self.wait { maintenance != nil }
            #expect(box.operations == 1 && controller.view.subviews.isEmpty)
            let owner = try #require(maintenance)
            let (observed, unlocked) = try await owner.value
            #expect(box.operations == 1 && controller.view.subviews.isEmpty)
            #expect(observed == generation)
            try #require(unlocked == 0)
            try await self.wait { box.completions == 1 || !controller.view.subviews.isEmpty }
            #expect(box.completions == 1 && box.failures == 0 && box.operations == 1)
            #expect(controller.view.subviews.isEmpty)
            #expect(board.types?.contains(.fileURL) == true)
            #expect(store.lastEvent()?.succeeded == true)
        }
    }

    @Test func offHasNoRetry() async throws {
        try await fixture { controller, store, clipboard, box in
            try store.configure(TransferOptions(enabled: false))
            _ = controller.view
            try await self.wait { box.completions == 1 }
            #expect(box.failures == 1 && box.operations == 1)
            #expect(controller.view.subviews.isEmpty)
            #expect(clipboard.string(forType: .string) == "before")
        }
    }
}

private extension NSView {
    func collectButtons() -> [NSButton] {
        if let button = self as? NSButton { return [button] }
        return subviews.flatMap { $0.collectButtons() }
    }
}
