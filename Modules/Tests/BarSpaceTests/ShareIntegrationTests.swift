import AppKit
import UniformTypeIdentifiers
import Testing
@testable import BarSpaceTransfer

/// Hold the test store lock from the provider callback until the main actor
/// deliberately releases it. The provider can be called off the main actor.
private final class HoldPublication: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let descriptor: Int32

    init(_ store: TransferStore) throws {
        descriptor = Darwin.open(store.root.appendingPathComponent("publication.lock").path,
                                 O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
    }
    deinit { Darwin.close(descriptor) }
    var count: Int { lock.withLock { calls } }
    func lockOnce() -> Bool {
        lock.withLock {
            calls += 1
            return calls == 1 && flock(descriptor, LOCK_EX | LOCK_NB) == 0
        }
    }
    func release() -> Bool { flock(descriptor, LOCK_UN) == 0 }
}

@Suite("系统分享输入与文件剪贴板")
@MainActor struct ShareIntegrationTests {
    private func scratch(_ body: @MainActor (NSPasteboard, TransferStore) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let board = NSPasteboard.withUniqueName()
        let store = try TransferStore(root: url)
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: url) }
        board.clearContents()
        try #require(board.setString("original", forType: .string))
        try await body(board, store)
    }

    private func makeZip(_ store: TransferStore) throws -> URL {
        let ticket = try store.begin(clipboardChange: -2)
        let initial = try ticket.stage(data: Data("只用于测试".utf8), name: "文字.txt")
        return try store.prepare(ticket, files: [initial]).archive
    }
    private func item(_ providers: [NSItemProvider]) -> NSExtensionItem {
        let item = NSExtensionItem()
        item.attachments = providers
        return item
    }

    private func assertFile(_ expected: URL, pasteboard: NSPasteboard) throws {
        let links = try #require(pasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL])
        #expect(links.count == 1)
        #expect(pasteboard.types?.contains(.fileURL) == true)
        let actual = try #require(links.first)
        #expect(expected.standardizedFileURL.path == actual.standardizedFileURL.path)
        try Archive.validate(actual)
    }

    @Test func fileURLRepresentation() async throws {
        try await scratch { board, store in
            let original = try self.makeZip(store)
            let provider = NSItemProvider(item: original as NSURL, typeIdentifier: UTType.fileURL.identifier)
            let file = try await ShareImport.copy([self.item([provider])], store: store, pasteboard: board)
            try self.assertFile(file, pasteboard: board)
            #expect(try Data(contentsOf: original) == Data(contentsOf: file))
            #expect(try store.maintain(currentChange: board.changeCount).protectedCount == 1)
        }
    }

    @Test func nativeContentsProvider() async throws {
        try await scratch { board, store in
            let zip = try self.makeZip(store)
            let provider = try #require(NSItemProvider(contentsOf: zip))
            let received = try await ShareImport.copy([self.item([provider])], store: store, pasteboard: board)
            try self.assertFile(received, pasteboard: board)
            #expect(try Data(contentsOf: received) == Data(contentsOf: zip))
        }
    }

    @Test func inaccessibleReferenceFallsBackOnlyToZipBytes() async throws {
        try await scratch { board, store in
            let original = try self.makeZip(store)
            let bytes = try Data(contentsOf: original)
            let missing = store.root.appendingPathComponent("已移走的原件.zip")
            let provider = NSItemProvider(item: missing as NSURL, typeIdentifier: UTType.fileURL.identifier)
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { reply in
                reply(Data("thumbnail".utf8), nil)
                return nil
            }
            provider.registerDataRepresentation(forTypeIdentifier: UTType.zip.identifier, visibility: .all) { reply in
                reply(bytes, nil)
                return nil
            }
            let copy = try await ShareImport.copy([self.item([provider])], store: store, pasteboard: board)
            #expect(try Data(contentsOf: copy) == bytes)
            let denied = NSItemProvider(item: missing as NSURL, typeIdentifier: UTType.fileURL.identifier)
            denied.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { reply in
                reply(Data("thumbnail".utf8), nil)
                return nil
            }
            let change = board.changeCount
            do {
                _ = try await ShareImport.copy([self.item([denied])], store: store, pasteboard: board)
                Issue.record("不应把缩略图当作原件")
            } catch { #expect((error as? TransferError) == .unreadable) }
            #expect(change == board.changeCount)
            try self.assertFile(copy, pasteboard: board)
        }
    }

    @Test func urlOriginalPrecedesThumbnailAndDoesNotFetchLinks() async throws {
        try await scratch { board, store in
            let zip = try self.makeZip(store)
            let link = try #require(URL(string: "https://example.invalid/sample/7"))
            for url in [zip, link] {
                let source = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.url.identifier)
                source.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { reply in
                    reply(Data("预览".utf8), nil)
                    return nil
                }
                try #require(source.registeredTypeIdentifiers.first == UTType.url.identifier)
                let output = try await ShareImport.copy([self.item([source])], store: store, pasteboard: board)
                if url.isFileURL {
                    #expect(try Data(contentsOf: output) == Data(contentsOf: zip))
                } else {
                    let unzip = Process()
                    let pipe = Pipe()
                    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                    unzip.arguments = ["-p", output.path]
                    unzip.standardOutput = pipe
                    try unzip.run()
                    let body = try pipe.fileHandleForReading.readToEnd()
                    unzip.waitUntilExit()
                    #expect(unzip.terminationStatus == 0 && body == Data(url.absoluteString.utf8))
                }
            }
        }
    }

    @Test func genericSourcePrecedesImagePreview() async throws {
        try await scratch { board, store in
            let original = try Data(contentsOf: self.makeZip(store))
            for available in [true, false] {
                let provider = NSItemProvider()
                provider.registerDataRepresentation(forTypeIdentifier: UTType.data.identifier, visibility: .all) { done in
                    if available { done(original, nil) }
                    else { done(nil, CocoaError(.fileReadNoPermission)) }
                    return nil
                }
                provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
                    done(Data("预览图不可替代原件".utf8), nil)
                    return nil
                }
                try #require(provider.registeredTypeIdentifiers == [UTType.data.identifier, UTType.png.identifier])
                let before = board.changeCount
                do {
                    let copy = try await ShareImport.copy([self.item([provider])], store: store, pasteboard: board)
                    #expect(available)
                    try self.assertFile(copy, pasteboard: board)
                    #expect(try Data(contentsOf: copy) == original)
                } catch {
                    #expect(!available)
                    #expect((error as? TransferError) == .unreadable)
                    #expect(board.changeCount == before)
                }
            }
        }
    }

    @Test func preservesExtensionAndDeduplicatesBody() async throws {
        try await scratch { _, store in
            let source = store.root.appendingPathComponent("PDF样例.pdf")
            try Data("pdf".utf8).write(to: source)
            let reference = NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)
            reference.suggestedName = "未带后缀"
            let message = "实际正文"
            let duplicate = NSItemProvider()
            duplicate.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { reply in
                reply(Data(message.utf8), nil)
                return nil
            }
            let attachments = self.item([reference, duplicate])
            attachments.attributedContentText = NSAttributedString(string: message)
            let ticket = try store.begin(clipboardChange: 0)
            let staged = try await ShareImport.collect([attachments], for: ticket)
            #expect(staged.count == 2)
            #expect(staged.first?.name == "未带后缀.pdf")
            #expect(try Data(contentsOf: staged[1].url) == Data(message.utf8))
        }
    }

    @Test func fileRepresentationIsStagedInCallback() async throws {
        try await scratch { board, store in
            let original = try self.makeZip(store)
            let provider = NSItemProvider()
            provider.suggestedName = "原来的名称.zip"
            provider.registerFileRepresentation(forTypeIdentifier: UTType.zip.identifier, fileOptions: [],
                visibility: .all) { reply in reply(original, false, nil); return nil }
            let file = try await ShareImport.copy([self.item([provider])], store: store, pasteboard: board)
            try self.assertFile(file, pasteboard: board)
            #expect(file.lastPathComponent == "原来的名称.zip")
            #expect(try Data(contentsOf: original) == Data(contentsOf: file))
        }
    }

    @Test func waitingForPublicationNeverReloadsOrStealsNewClipboard() async throws {
        enum Outcome { case publish, cancel, replace, timeout }
        for outcome in [Outcome.publish, .cancel, .replace, .timeout] {
            try await scratch { board, store in
                let original = try self.makeZip(store)
                let gate = try HoldPublication(store)
                let provider = NSItemProvider()
                provider.registerFileRepresentation(forTypeIdentifier: UTType.zip.identifier,
                    fileOptions: [], visibility: .all) { reply in
                    if gate.lockOnce() { reply(original, false, nil) }
                    else { reply(nil, false, CocoaError(.fileReadUnknown)) }
                    return nil
                }
                let initial = board.changeCount
                let operation = Task { @MainActor in
                    try await ShareImport.copy([self.item([provider])], store: store, pasteboard: board)
                }
                defer { operation.cancel() }
                let until = ContinuousClock.now + .seconds(4)
                while gate.count == 0 && ContinuousClock.now < until {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(gate.count == 1)
                try await Task.sleep(for: .milliseconds(120))
                #expect(board.changeCount == initial && store.lastEvent() == nil)
                if outcome == .cancel { operation.cancel() }
                if outcome == .replace {
                    board.clearContents()
                    try #require(board.setString("新复制", forType: .string))
                }
                if outcome != .timeout { try #require(gate.release()) }
                do {
                    let copy = try await operation.value
                    #expect(outcome == .publish)
                    try self.assertFile(copy, pasteboard: board)
                    #expect(try Data(contentsOf: original) == Data(contentsOf: copy))
                    #expect(try store.maintain(currentChange: board.changeCount).count == 1)
                } catch {
                    let issue = error as? TransferError
                    switch outcome {
                    case .publish: Issue.record("短暂锁冲突后未成功发布")
                    case .replace: #expect(issue == .superseded)
                    case .cancel: #expect(issue == .cancelled)
                    case .timeout:
                        try #require(gate.release())
                        #expect(issue == .storageBusy)
                    }
                    #expect(try !store.hasPublishedItems())
                    #expect(board.string(forType: .string) == (outcome == .replace ? "新复制" : "original"))
                }
                #expect(gate.count == 1)
            }
        }
    }

    @Test func plainTextAndMixedTypes() async throws {
        try await scratch { board, store in
            let provider = NSItemProvider(object: "示例消息" as NSString)
            let pdf = NSItemProvider()
            pdf.suggestedName = "示例.pdf"
            pdf.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { reply in
                reply(Data("%PDF-1.0".utf8), nil)
                return nil
            }
            let file = try await ShareImport.copy([self.item([provider, pdf])], store: store, pasteboard: board)
            try self.assertFile(file, pasteboard: board)
            let textOnly = NSExtensionItem()
            textOnly.attributedContentText = NSAttributedString(string: "消息")
            let next = try await ShareImport.copy([textOnly], store: store, pasteboard: board)
            try self.assertFile(next, pasteboard: board)
            #expect(next != file)
        }
    }

    @Test func separateBodyAndAttachment() async throws {
        try await scratch { board, store in
            let pdf = NSItemProvider()
            pdf.suggestedName = "附件.pdf"
            pdf.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { reply in
                reply(Data("%PDF-1.0".utf8), nil)
                return nil
            }
            let item = self.item([pdf])
            item.attributedContentText = NSAttributedString(string: "正文和附件同时收到")
            item.attributedTitle = NSAttributedString(string: "忽略这个标题")
            let file = try await ShareImport.copy([item], store: store, pasteboard: board)
            let inspect = Process()
            inspect.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            inspect.arguments = ["-B", "-c", """
import zipfile, sys
with zipfile.ZipFile(sys.argv[1]) as archive:
    assert archive.namelist()==['聊天记录.txt','附件.pdf'],archive.namelist()
    assert archive.read('聊天记录.txt').decode()=='正文和附件同时收到'
    assert archive.read('附件.pdf')==b'%PDF-1.0'
""", file.path]
            try inspect.run()
            inspect.waitUntilExit()
            #expect(inspect.terminationStatus == 0)
        }
    }

    @Test func recopiedURLRemainsPasteablePastExpiration() async throws {
        try await scratch { board, store in
            let item = self.item([NSItemProvider(object: "示例消息" as NSString)])
            let file = try await ShareImport.copy([item], store: store, pasteboard: board)
            let generation = board.changeCount
            board.clearContents()
            #expect(board.writeObjects([file as NSURL]))
            #expect(board.changeCount != generation)
            let future = Date().addingTimeInterval(172800)
            let after = try store.maintain(currentChange: board.changeCount,
                                            mayContainFile: board.types?.contains(.fileURL) != false, now: future)
            #expect(after.protectedCount == 1)
            try self.assertFile(file, pasteboard: board)
            board.clearContents()
            #expect(board.setString("已替换", forType: .string))
            let next = try store.maintain(currentChange: board.changeCount,
                                           mayContainFile: board.types?.contains(.fileURL) != false, now: future)
            #expect(next.count == 0)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func refusesPartialPublication() async throws {
        try await scratch { board, store in
            let provider = NSItemProvider(object: "示例消息" as NSString)
            let broken = NSItemProvider()
            do {
                _ = try await ShareImport.copy([self.item([provider, broken])], store: store, pasteboard: board)
                Issue.record("缺附件仍然发布")
            } catch { #expect((error as? TransferError) == .unsupported) }
            #expect(board.string(forType: .string) == "original")
            let remaining = try store.maintain(currentChange: board.changeCount)
            #expect(remaining.count == 0)
        }
    }

    @Test func cancellationUnblocksStalledProvider() async throws {
        try await scratch { board, store in
            let slow = NSItemProvider()
            slow.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { _ in nil }
            let task = Task { @MainActor in
                try await ShareImport.copy([self.item([slow])], store: store, pasteboard: board)
            }
            try await Task.sleep(for: .milliseconds(40))
            task.cancel()
            do { _ = try await task.value; Issue.record("取消后仍发布") }
            catch { #expect((error as? TransferError) == .cancelled) }
            #expect(board.string(forType: .string) == "original")
        }
    }
}
