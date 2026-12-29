// Installed only in a disposable Release host by check-updates init --continuity.
import AppKit
import BarSpaceCore
import CryptoKit
import Sparkle

@MainActor enum ContinuityRehearsal {
    static let board = NSPasteboard.withUniqueName()
    private static let folder = URL(fileURLWithPath: __LAB_DIRECTORY__, isDirectory: true)
    private static let original = folder.appendingPathComponent("synthetic.txt")
    private static let text = "栏间 · continuity \(identifier)"
    private static let bytes = Data("file · \(identifier)".utf8)
    private static let identifier = "__LAB_IDENTIFIER__"
    private static let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    private static var armed = false
    private struct Failure: Error { let step: String }

    private static func require(_ value: Bool, _ step: String) throws {
        if !value { throw Failure(step: step) }
    }

    static func start(_ model: AppModel) async {
        let installed = folder.appendingPathComponent("Installed/BarSpace Lab.app")
        guard Bundle.main.bundleIdentifier == identifier,
              Bundle.main.bundleURL.resolvingSymlinksInPath().path == installed.resolvingSymlinksInPath().path,
              Bundle.main.infoDictionary?["BarSpaceUpdateChannel"] as? String == "rehearsal",
              PreferencesRepository.local.directory.path == folder.appendingPathComponent("data").path,
              !model.testing else { return }
        do {
            if build == "6", CommandLine.arguments.contains("--continuity-rehearsal") {
                try require(model.updates.enabled && !model.updates.automatic, "updater")
                try require(model.shelf.items.isEmpty && !model.awake.needsStop, "unexpected starting state")
                try require(!model.recoveryRequired && model.prefs.isEnabled(.shelf) &&
                            model.prefs.isEnabled(.awake) && model.prefs.clipboardRecording == false &&
                            model.prefs.awakeMode == .system && model.nextAwakeMinutes == 0, "preferences")
                try Data(identifier.utf8).write(to: folder.appendingPathComponent("started"), options: .withoutOverwriting)
                try await seed(model.shelf)
                try require(!model.awake.needsStop && model.prefs.awakeMode == .system &&
                            model.nextAwakeMinutes == 0, "session changed during preparation")
                model.toggleAwake()
                armed = snapshot(model, "before")
                if armed { model.updates.check() }
                else { model.awake.stop() }
            } else if build == "9", FileManager.default.fileExists(atPath: folder.appendingPathComponent("before.json").path) {
                // Read only. A new host must obtain everything from the product's handoff.
                _ = snapshot(model, "after")
            }
        } catch {
            report("error", ["step": (error as? Failure)?.step ?? "fixture or evidence I/O"])
        }
    }

    static func aborted(_ model: AppModel?, _ error: NSError) {
        guard armed, let model else { return }
        _ = snapshot(model, "abort", error)
    }

    private static func image() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 24, bitsPerPixel: 24),
              let pixels = bitmap.bitmapData else { throw Failure(step: "bitmap") }
        for i in 0..<192 { pixels[i] = UInt8(i) }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure(step: "png") }
        return data
    }

    private static func seed(_ shelf: ShelfStore) async throws {
        defer { board.clearContents() }
        _ = board.prepareForNewContents(with: [.currentHostOnly])
        try require(board.setString(text, forType: .string), "text")
        try require(await shelf.record(from: board), "record text")
        _ = board.prepareForNewContents(with: [.currentHostOnly])
        let png = try image()
        try Data(SHA256.hash(data: png)).write(to: folder.appendingPathComponent("png.digest"), options: .withoutOverwriting)
        try require(board.setData(png, forType: .png), "png")
        try require(await shelf.captureCurrent(from: board), "save image")
        try bytes.write(to: original, options: .withoutOverwriting)
        _ = board.prepareForNewContents(with: [.currentHostOnly])
        try require(board.setString(original.absoluteString, forType: .fileURL), "file URL")
        try require(await shelf.record(from: board), "record file")
        guard let file = shelf.items.first, file.kind == .file else { throw Failure(step: "file") }
        shelf.togglePin(file.id)
        let end = ContinuousClock.now + .seconds(10)
        while shelf.pinningID != nil && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        guard let pinned = shelf.items.first, pinned.id == file.id, pinned.hasBackup, pinned.isPinned,
              let backup = pinned.fileURL, ShelfStorage.owns(backup),
              try Data(contentsOf: backup) == bytes else { throw Failure(step: "pinned backup") }
        try FileManager.default.removeItem(at: original)
    }

    private static func snapshot(_ model: AppModel, _ stage: String, _ error: NSError? = nil) -> Bool {
        let begin = DispatchTime.now().uptimeNanoseconds
        model.awake.refresh()
        let session = model.awake.session
        let manual = model.awake.running && session?.mode == .system && session?.deadline == nil
        let items = model.shelf.items
        let history = items.filter { $0.belongs(to: .history) }.map { String(describing: $0.kind) }
        let saved = items.filter { $0.belongs(to: .saved) }.map { String(describing: $0.kind) }
        func writer(_ kind: ShelfItem.Kind) -> NSPasteboardItem? {
            items.first { $0.kind == kind }?.dragWriter() as? NSPasteboardItem
        }
        let textMatches = writer(.text)?.string(forType: .string) == text
        let png = writer(.image)?.data(forType: .png)
        let digest = try? Data(contentsOf: folder.appendingPathComponent("png.digest"))
        let imageMatches = png.map { Data(SHA256.hash(data: $0)) == digest } ?? false
        let file = items.first { $0.kind == .file }
        var fileMatches = false
        if let url = file?.fileURL, ShelfStorage.owns(url),
           writer(.file)?.string(forType: .fileURL) == url.absoluteString {
            fileMatches = (try? Data(contentsOf: url)) == bytes
        }
        let deleted = !FileManager.default.fileExists(atPath: original.path)
        let ok = items.count == 3 && history == ["file", "text"] && saved == ["file", "image"] &&
            textMatches && imageMatches && fileMatches && deleted && manual && !model.updates.preparing
        var fields: [String: Any] = ["beginNS": begin, "endNS": DispatchTime.now().uptimeNanoseconds,
            "history": history, "saved": saved, "count": items.count, "manualSystem": manual,
            "text": textMatches, "png": imageMatches, "file": fileMatches, "sourceDeleted": deleted,
            "preparing": model.updates.preparing, "intact": ok]
        if let error {
            fields.merge(ContinuityFailure.classify(error)) { _, new in new }
        }
        return report(stage, fields) && ok
    }

    @discardableResult private static func report(_ stage: String, _ values: [String: Any]) -> Bool {
        var row = values
        row["pid"] = getpid()
        row["build"] = build
        row["bundle"] = Bundle.main.bundleIdentifier
        do {
            try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
                .write(to: folder.appendingPathComponent(stage + ".json"), options: .atomic)
            return true
        } catch { NSLog("BarSpace Lab could not write %@", stage); return false }
    }
}

// Inspect messages in memory only. Do not persist localized text, userInfo or arbitrary domains.
enum ContinuityFailure {
    private static func rejection(_ text: String?) -> Bool {
        guard let text else { return false }
        return ["此更新未正确签名，无法验证其真实性",
                "此更新並未正確簽署且無法驗證",
                "The update is improperly signed and could not be validated"]
            .contains { text.localizedCaseInsensitiveContains($0) }
    }

    static func classify(_ error: NSError) -> [String: Any] {
        var pending = [error]
        var seen = Set<ObjectIdentifier>()
        var chain = [[String: Any]]()
        var hasCode = false, hasMessage = false
        while let current = pending.popLast(), seen.count < 32 {
            guard seen.insert(ObjectIdentifier(current)).inserted else { continue }
            let sparkle = current.domain == SUSparkleErrorDomain
            let code = sparkle && current.code == SUError.signatureError.rawValue
            let description = rejection(current.localizedDescription)
            let reason = rejection(current.localizedFailureReason)
            let recovery = rejection(current.localizedRecoverySuggestion)
            hasCode = hasCode || code
            hasMessage = hasMessage || description || reason || recovery
            chain.append(["sparkle": sparkle, "code": current.code, "signatureCode": code,
                          "signatureDescription": description, "signatureReason": reason,
                          "signatureRecovery": recovery])
            if let children = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                pending.append(contentsOf: children.prefix(32))
            }
            if let cause = current.userInfo[NSUnderlyingErrorKey] as? NSError { pending.append(cause) }
        }
        let wrapper = error.domain == SUSparkleErrorDomain && error.code == SUError.installationError.rawValue
        return ["errorCode": error.code, "errorDomain": error.domain == SUSparkleErrorDomain ? "Sparkle" : "other",
                "errorChain": chain, "signatureCode": hasCode, "signatureMessage": hasMessage,
                "signatureError": hasCode || (wrapper && hasMessage)]
    }
}
