import Foundation
import Testing
@testable import BarSpaceTransfer

private final class TestBundleMarker: NSObject {}

@Suite("微信复制 · 文件与并发")
struct TransferTests {
    private func sample(_ action: (TransferStore, URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        try action(TransferStore(root: base.appendingPathComponent("Store", isDirectory: true)), base)
    }

    /// Use a separate ZIP implementation to verify bytes, UTF-8 names and CRC.
    private func external(_ script: String, archive: URL) throws {
        let py = Process()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        py.arguments = ["-B", "-c", "import zipfile, sys\npath=sys.argv[1]\n" + script, archive.path]
        try py.run()
        py.waitUntilExit()
        try #require(py.terminationStatus == 0)
    }

    private func staged(_ store: TransferStore, _ stamp: Int = 10) throws -> PreparedTransfer {
        let ticket = try store.begin(clipboardChange: stamp)
        return try store.prepare(ticket, files: [ticket.stage(data: Data("消息".utf8), name: "聊天.txt")])
    }

    @Test func updateWaitsForAllCopiesWithoutSerializingThem() throws {
        try sample { store, _ in
            let other = try TransferStore(root: store.root)
            do {
                let first = try store.reserveCopy()
                let second = try other.reserveCopy()
                withExtendedLifetime((first, second)) {
                    _ = #expect(throws: TransferError.storageBusy) { try other.reserveUpdate() }
                }
            }
            do {
                let installing = try store.reserveUpdate()
                withExtendedLifetime(installing) {
                    #expect(throws: TransferError.storageBusy) { try other.reserveCopy() }
                    #expect(throws: TransferError.storageBusy) { try other.reserveUpdate() }
                }
            }
            _ = try other.reserveCopy()
        }
    }

    @Test func unicodeLooseFiles() throws {
        try sample { store, base in
            #expect(try !store.hasPublishedItems())
            let source = base.appendingPathComponent("图.png")
            try Data([137, 80, 78, 71]).write(to: source)
            let ticket = try store.begin(clipboardChange: 7)
            let files = try [
                ticket.stage(data: Data("你好，栏间。".utf8), name: "聊天记录.txt"),
                ticket.stage(file: source),
                ticket.stage(data: Data("PDF".utf8), name: "讨论.pdf"),
                ticket.stage(data: Data("PDF2".utf8), name: "讨论.PDF"),
                ticket.stage(data: Data(), name: "../草稿:一.txt")
            ]
            let prepared = try store.prepare(ticket, files: files)
            var owner = 7
            let final = try store.commit(prepared, currentChange: { owner }) { url in
                #expect(url.isFileURL)
                #expect(FileManager.default.fileExists(atPath: url.path))
                owner += 1
                return owner
            }
            try external("""
with zipfile.ZipFile(path) as z:
    assert z.namelist() == ['聊天记录.txt','图.png','讨论.pdf','讨论 (2).PDF','_草稿_一.txt'],z.namelist()
    assert z.read('聊天记录.txt').decode('utf-8')=='你好，栏间。'
    assert z.read('图.png')==bytes([137,80,78,71])
    assert z.read('讨论 (2).PDF')==b'PDF2'
    assert z.testzip() is None
""", archive: final)
            #expect(try store.hasPublishedItems())
            #expect(store.lastEvent()?.succeeded == true)
            #expect(try Data(contentsOf: source) == Data([137, 80, 78, 71]))
            #expect(!FileManager.default.fileExists(atPath: ticket.staging.path))
        }
    }

    @Test func existingZipUntouched() throws {
        try sample { store, base in
            let source = base.appendingPathComponent("合并转发.zip")
            try external("""
with zipfile.ZipFile(path,'w',zipfile.ZIP_DEFLATED) as z:
    z.writestr('内容/微信.txt','你好 🤝')
    z.writestr('图片/示例.png',bytes(range(256)))
""", archive: source)
            func copy(change: Int) throws -> URL {
                let ticket = try store.begin(clipboardChange: change)
                let item = try store.prepare(ticket, files: [ticket.stage(file: source)])
                return try store.commit(item, currentChange: { change }) { _ in change + 1 }
            }
            let identical = try copy(change: 7)
            let another = try copy(change: 8)
            #expect(identical != another)
            #expect(identical.lastPathComponent == source.lastPathComponent)
            #expect(try Data(contentsOf: source) == Data(contentsOf: identical))
            #expect(try Data(contentsOf: source) == Data(contentsOf: another))
            #expect(throws: TransferError.tooLarge) { try Archive.validate(another, maxExpanded: 255) }
        }
    }

    @Test func damagedOrUnsafeFiles() throws {
        try sample { store, base in
            let source = base.appendingPathComponent("broken.zip")
            try external("""
with zipfile.ZipFile(path,'w') as z:
    z.writestr('chat.txt',b'fakechat')
with open(path,'r+b') as f:
    payload=f.read()
    f.seek(0)
    f.write(payload.replace(b'fakechat',b'broken!!'))
""", archive: source)
            let t = try store.begin(clipboardChange: 1)
            let attachment = try t.stage(file: source)
            #expect(throws: TransferError.invalidArchive) { try store.prepare(t, files: [attachment]) }
            store.noteFailure(t)
            #expect(store.lastEvent()?.succeeded == false)
            try external("""
with zipfile.ZipFile(path,'w') as z:
    z.writestr('../escape.txt', b'x')
""", archive: source)
            #expect(throws: TransferError.invalidArchive) { try Archive.validate(source) }
            try Data([80, 75, 3, 4]).write(to: source)
            #expect(throws: TransferError.invalidArchive) { try Archive.validate(source) }
            let link = base.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
            let t2 = try store.begin(clipboardChange: 1)
            defer { store.discard(t2) }
            #expect(throws: TransferError.unreadable) { try t2.stage(file: link) }
            #expect(throws: TransferError.unreadable) { try t2.stage(file: base) }
            #expect(throws: TransferError.noItems) { try store.prepare(t2, files: []) }
        }
    }

    @Test func latestRequestAndPasteboardWin() throws {
        try sample { store, _ in
            let first = try staged(store)
            let latest = try staged(TransferStore(root: store.root))
            var publications = 0
            #expect(throws: TransferError.superseded) {
                try store.commit(first, currentChange: { 10 }, publish: { _ in publications += 1; return 11 })
            }
            var count = 9
            #expect(throws: TransferError.superseded) {
                try store.commit(latest, currentChange: { count += 1; return count },
                                 publish: { _ in publications += 1; return 12 })
            }
            #expect(publications == 0)
            #expect(try store.maintain(currentChange: 11) == TransferSummary())
        }
    }

    @Test func failureOrDisableDoesNotPublish() throws {
        try sample { store, _ in
            let first = try staged(store)
            try store.configure(.init(enabled: false))
            #expect(throws: TransferError.disabled) { try store.begin(clipboardChange: 10) }
            #expect(throws: TransferError.disabled) {
                try store.commit(first, currentChange: { 10 }, publish: { _ in Issue.record("停用后发布"); return 11 })
            }
            try store.configure(.init(enabled: true, retentionHours: -1))
            #expect(try store.options().retentionHours == 24)
            let second = try staged(store)
            #expect(throws: TransferError.clipboard) {
                try store.commit(second, currentChange: { 10 }, publish: { _ in throw TransferError.clipboard })
            }
            #expect(try store.maintain(currentChange: 10).count == 0)
            #expect(Archive.error(ENOSPC) == .insufficientSpace)
        }
    }

    @Test func cleanupNeverTraversesLinksOrDeletesCurrent() throws {
        try sample { store, base in
            try store.configure(.init(retentionHours: 1))
            let stamp = Date()
            let file = try store.commit(staged(store), now: stamp, currentChange: { 10 }, publish: { _ in 11 })
            let fm = FileManager.default
            let link = file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            let sentinel = base.appendingPathComponent("keep")
            try fm.createDirectory(at: sentinel, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: link, withDestinationURL: sentinel)
            #expect(try store.maintain(currentChange: 12, mayContainFile: false, now: stamp.addingTimeInterval(3599)).count == 1)
            let late = stamp.addingTimeInterval(10 * 86400)
            let summary = try store.maintain(currentChange: 11, now: late)
            #expect(summary.count == 1 && summary.protectedCount == 1)
            #expect(try summary.bytes == Data(contentsOf: file).count)
            #expect(try store.maintain(currentChange: 12, mayContainFile: false, now: late).count == 0)
            #expect(!fm.fileExists(atPath: file.path))
            #expect(fm.fileExists(atPath: sentinel.path))
        }
    }

    @Test func cleanupRequiresOwnerAndFileIdentity() throws {
        try sample { store, _ in
            let fm = FileManager.default
            let first = try store.commit(staged(store), currentChange: { 10 }, publish: { _ in 11 })
            let changed = try store.commit(staged(store), currentChange: { 10 }, publish: { _ in 12 })
            let other = first.deletingLastPathComponent().appendingPathComponent("无关.txt")
            try Data("keep".utf8).write(to: other)
            try Data("已替换".utf8).write(to: changed, options: .atomic)
            let pending = store.root.appendingPathComponent("Incoming")
            let unknown = pending.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: unknown, withIntermediateDirectories: false)
            let file = unknown.appendingPathComponent("unknown")
            try Data("keep".utf8).write(to: file)
            let ticket = try store.begin(clipboardChange: 12)
            let abandoned = try ticket.stage(data: Data([1]), name: "test")
            let neighbour = ticket.staging.appendingPathComponent("new")
            try Data("keep".utf8).write(to: neighbour)
            _ = try store.maintain(currentChange: 13, mayContainFile: false, now: Date().addingTimeInterval(172800))
            #expect(!fm.fileExists(atPath: first.path))
            #expect(!fm.fileExists(atPath: abandoned.url.path))
            #expect(try Data(contentsOf: changed) == Data("已替换".utf8))
            for url in [other, file, neighbour] { #expect(try Data(contentsOf: url) == Data("keep".utf8)) }
        }
    }

    @Test func rejectSubstitutedParent() throws {
        try sample { store, base in
            let fm = FileManager.default
            let path = store.root.appendingPathComponent("Incoming")
            try fm.moveItem(at: path, to: base.appendingPathComponent("earlier"))
            try fm.createSymbolicLink(at: path, withDestinationURL: base)
            #expect(throws: TransferError.unavailable) { try store.maintain(currentChange: 0) }
            #expect(throws: TransferError.unavailable) { try store.begin(clipboardChange: 0) }
        }
    }

    @Test func genericDataPreservesZipAndOfficeIsNotMisclassified() throws {
        try sample { store, _ in
            let original = try staged(store)
            let bytes = try Data(contentsOf: original.archive)
            let ticket = try store.begin(clipboardChange: 1)
            let zip = try ticket.stage(data: bytes, name: "附件")
            let doc = try ticket.stage(data: bytes, name: "文档.docx")
            #expect(zip.isZip && !doc.isZip)
            let prep = try store.prepare(ticket, files: [zip])
            #expect(try Data(contentsOf: prep.archive) == bytes)
        }
    }

    @Test func cancelledTicketRejectsLateCallbacks() throws {
        try sample { store, base in
            let original = base.appendingPathComponent("消息.pdf")
            try Data("user file".utf8).write(to: original)
            let ticket = try store.begin(clipboardChange: 1)
            let other = ticket
            store.discard(ticket)
            #expect(throws: TransferError.cancelled) { try other.stage(file: original) }
            #expect(throws: TransferError.cancelled) { try other.stage(data: Data([1]), name: "extra") }
            #expect(!FileManager.default.fileExists(atPath: ticket.staging.path))
            #expect(try Data(contentsOf: original) == Data("user file".utf8))
        }
    }

    @Test func cancelledStreamingVerificationStops() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try TransferStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = try staged(store)
        let task = Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { try Archive.validate(job.archive); return false }
            catch { return (error as? TransferError) == .cancelled }
        }
        let stopped = await task.value
        #expect(stopped)
    }

    @Test func damagedPreparedItemDoesNotReachClipboard() throws {
        try sample { store, _ in
            let pending = try staged(store)
            try Data("replaced".utf8).write(to: pending.archive, options: .atomic)
            var attempted = false
            #expect(throws: TransferError.unreadable) {
                try store.commit(pending, currentChange: { 10 }, publish: { _ in attempted = true; return 11 })
            }
            #expect(!attempted)
            #expect(try !store.hasPublishedItems())
        }
    }

    @Test func nestedZipMustBeValidAndUntouched() throws {
        try sample { store, base in
            let source = base.appendingPathComponent("微信.zip")
            for kind in ["corrupt", "traversal", "valid"] {
                let ticket = try store.begin(clipboardChange: 1)
                defer { store.discard(ticket) }
                if kind == "corrupt" {
                    try Data([80,75,3,4]).write(to: source)
                } else {
                    let name = kind == "traversal" ? "../out.txt" : "聊天记录.txt"
                    try external("with zipfile.ZipFile(path,'w') as z:\n    z.writestr('\(name)','测试内容')", archive: source)
                }
                let before = try Data(contentsOf: source)
                let inputs = try [ticket.stage(file: source), ticket.stage(data: Data("正文".utf8), name: "正文.txt")]
                if kind == "valid" {
                    let file = try store.prepare(ticket, files: inputs).archive
                    let original = before.base64EncodedString()
                    try external("""
import base64
with zipfile.ZipFile(path) as z:
    assert z.read('微信.zip') == base64.b64decode('\(original)')
    assert z.read('正文.txt') == '正文'.encode()
""", archive: file)
                } else {
                    #expect(throws: TransferError.invalidArchive) { try store.prepare(ticket, files: inputs) }
                }
                #expect(try Data(contentsOf: source) == before)
            }
        }
    }

    @Test func receiptIsNotAUserDirectory() throws {
        try sample { store, _ in
            let request = store.root.appendingPathComponent("request")
            try FileManager.default.createDirectory(at: request, withIntermediateDirectories: false)
            let marker = request.appendingPathComponent("非应用数据")
            try Data([5, 0, 7]).write(to: marker)
            #expect(throws: TransferError.unavailable) { try store.configure(.init(enabled: false)) }
            #expect(throws: TransferError.unavailable) { try store.begin(clipboardChange: 1) }
            #expect(try Data(contentsOf: marker) == Data([5, 0, 7]))
        }
    }

    @Test func cleanupRechecksVersionDuringDeletion() throws {
        try sample { store, _ in
            let file = try store.commit(staged(store), currentChange: { 10 }, publish: { _ in 11 })
            let later = Date().addingTimeInterval(172800)
            var confirmed = false
            #expect(throws: TransferError.superseded) {
                try store.maintain(currentChange: 12, mayContainFile: false, now: later) {
                    confirmed = true
                    return 13
                }
            }
            #expect(confirmed)
            #expect(FileManager.default.fileExists(atPath: file.path))
            let summary = try store.maintain(currentChange: 13, mayContainFile: true, now: later)
            #expect(summary.protectedCount == 1)
            try Archive.validate(file)
        }
    }

    @Test func abruptExitDuringPrivateStagingCanBeRecovered() throws {
        // Exit an isolated test process without close(), defer or cancellation.
        // Only a generated token is passed back to its parent.
        let id = UUID()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("BarSpaceInterrupted-\(id.uuidString)", isDirectory: true)
        try #require(!fm.fileExists(atPath: root.path))
        defer { try? fm.removeItem(at: root) }
        let products = Bundle(for: TestBundleMarker.self).bundleURL.deletingLastPathComponent()
        let child = Process()
        child.executableURL = products.appendingPathComponent("StagingCrashProbe")
        child.arguments = [id.uuidString]
        try child.run()
        child.waitUntilExit()
        try #require(child.terminationReason == .exit && child.terminationStatus == 77)
        let incoming = root.appendingPathComponent("Incoming", isDirectory: true)
        func entries() throws -> [String] { try fm.contentsOfDirectory(atPath: incoming.path) }
        try #require(try entries().count == 3)
        let store = try TransferStore(root: root)
        _ = try store.maintain(currentChange: 19, mayContainFile: false)
        #expect(try entries().count == 3)
        _ = try store.maintain(currentChange: 19, mayContainFile: false, now: Date().addingTimeInterval(172800))
        #expect(try entries().isEmpty)
        #expect(try !store.hasPublishedItems())
    }

    @Test func finalChunkDuringCancellationKeepsRecoveryRecord() throws {
        try sample { store, _ in
            for output in [false, true] {
                let ticket = try store.begin(clipboardChange: 1)
                let parent = output ? ticket.staging.appendingPathComponent("Output", isDirectory: true) : ticket.staging
                if output { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false) }
                let path = parent.appendingPathComponent(output ? PendingWrite.archiveName : UUID().uuidString)
                let fd = try ticket.openTrackedFile(path, output: output)
                let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try writer.write(contentsOf: Data([1, 2]))
                ticket.lifetime.end()
                let root = try StorageDirectory(ticket.staging.deletingLastPathComponent())
                #expect(throws: TransferError.storageBusy) {
                    try StagingManifest.clear(id: ticket.id, from: root) {
                        try writer.write(contentsOf: Data([3]))
                    }
                }
                try writer.close()
                let journal = ticket.staging.appendingPathComponent(StagingManifest.file)
                #expect(FileManager.default.fileExists(atPath: journal.path))
                #expect(try Data(contentsOf: path) == Data([1, 2, 3]))
                store.discard(ticket)
                #expect(!FileManager.default.fileExists(atPath: ticket.staging.path))
            }
        }
    }

    @Test func unfinishedWriteCannotAdoptAReplacementOrItsNeighbor() throws {
        try sample { store, _ in
            let ticket = try store.begin(clipboardChange: 2)
            let pending = ticket.staging.appendingPathComponent(UUID().uuidString)
            let fd = try ticket.openTrackedFile(pending)
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).close()
            let replacement = Data("不属于本次导入".utf8)
            try replacement.write(to: pending, options: .atomic)
            let neighbor = ticket.staging.appendingPathComponent(UUID().uuidString)
            try replacement.write(to: neighbor)
            #expect(throws: TransferError.unreadable) { try ticket.record(pending) }
            _ = try store.maintain(currentChange: 3, mayContainFile: false, now: Date().addingTimeInterval(172800))
            #expect(try Data(contentsOf: pending) == replacement)
            #expect(try Data(contentsOf: neighbor) == replacement)
        }
    }

    @Test func replacingDuringClipboardCheckDoesNotDeleteReplacement() throws {
        try sample { store, _ in
            let file = try store.commit(staged(store), currentChange: { 10 }, publish: { _ in 11 })
            let marker = Data("新文件应当保留".utf8)
            var replaced = false
            _ = try store.maintain(currentChange: 12, mayContainFile: false,
                                   now: Date().addingTimeInterval(172800)) {
                if !replaced {
                    do {
                        try marker.write(to: file, options: .atomic)
                        replaced = true
                    } catch { Issue.record("样例替换失败") }
                }
                return 12
            }
            try #require(replaced)
            try #require(FileManager.default.fileExists(atPath: file.path))
            #expect(try Data(contentsOf: file) == marker)
        }
    }

    @Test func disableRevokesPreviousIntent() throws {
        try sample { store, _ in
            let prior = TransferIntent(clipboardChange: 1)
            let ticket = try store.begin(intent: prior)
            defer { store.discard(ticket) }
            try store.configure(.init(enabled: false))
            try store.configure(.init(enabled: true))
            #expect(throws: TransferError.superseded) { try store.begin(intent: prior) }
            let current = try store.begin(clipboardChange: 1)
            store.discard(current)
        }
    }

    @Test func largeFileAndLongName() throws {
        try sample { store, _ in
            let ticket = try store.begin(clipboardChange: 2)
            defer { store.discard(ticket) }
            let data = Data(repeating: 0x57, count: 8_388_609)
            let file = try ticket.stage(data: data, name: String(repeating: "🗒️", count: 90) + ".pdf")
            #expect(file.name.utf8.count <= 180 && file.name.hasSuffix(".pdf"))
            let item = try store.prepare(ticket, files: [file])
            try external("""
with zipfile.ZipFile(path) as z:
    assert z.read(z.namelist()[0])==b'W'*8388609
""", archive: item.archive)
        }
    }
}
