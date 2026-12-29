import Foundation
import CryptoKit
import Darwin

/// A one-use ticket for the two builds participating in a Sparkle restart.
/// Only the random key and directory id go in the application domain. The index
/// is encrypted, short lived and never contains another copy of large payloads.
@MainActor final class UpdateContinuity {
    struct Context {
        let application: String
        let location: String
        let build: Int
        let defaults: UserDefaults
        let root: URL
        let preference: String

        init(application: String, location: String, build: Int, defaults: UserDefaults,
             temporary: URL = FileManager.default.temporaryDirectory) {
            self.application = application
            self.location = location
            self.build = build
            self.defaults = defaults
            let identity = Data(SHA256.hash(data: Data(location.utf8))).base64EncodedString()
            preference = "BarSpace.PendingRestart.v1." + identity
            root = temporary.appendingPathComponent(application + ".update-v1", isDirectory: true)
        }
    }

    private struct Ticket: Codable {
        let id: UUID
        let key: Data
        let boot: String
        let started: UInt64
    }

    private struct Index: Codable {
        let application: String
        let location: String
        let source, target: Int
        let boot: String
        let started: UInt64
        let clipboard: Data?
        let awake: AwakeUpdateSession?
    }

    private static let maximum = 8 * 1_048_576
    private let context: Context
    let directory: URL
    private let ticket: Data
    private let index: Index
    private var bridge: AwakeUpdateBridge?
    private var awakeDone = false
    private var clipboardDone = false
    var pendingClipboard: Bool { index.clipboard != nil && !clipboardDone }

    private init(context: Context, directory: URL, ticket: Data, index: Index) {
        self.context = context
        self.directory = directory
        self.ticket = ticket
        self.index = index
    }

    private static func boot() throws -> String {
        var bytes = [CChar](repeating: 0, count: 64)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0,
              length == 37 else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: bytes.prefix(36).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func fresh(bootID: String, started: UInt64) throws -> Bool {
        var clock = mach_timebase_info_data_t()
        let now = mach_continuous_time()
        guard mach_timebase_info(&clock) == KERN_SUCCESS, clock.denom > 0,
              bootID == (try boot()), now >= started else { return false }
        return Double(now - started) * Double(clock.numer) / Double(clock.denom) < 180e9
    }

    private static func checkDirectory(_ url: URL) throws {
        var entry = stat()
        guard lstat(url.path, &entry) == 0, entry.st_uid == geteuid(),
              entry.st_mode & S_IFMT == S_IFDIR, entry.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    private static func readIndex(_ directory: URL) throws -> Data {
        try checkDirectory(directory.deletingLastPathComponent())
        try checkDirectory(directory)
        let file = directory.appendingPathComponent("session")
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var entry = stat()
        guard fstat(fd, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1,
              entry.st_uid == geteuid(), entry.st_mode & 0o077 == 0, entry.st_size > 0,
              entry.st_size <= maximum, let bytes = try handle.read(upToCount: maximum + 1),
              bytes.count == entry.st_size else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }

    private static func load(_ data: Data, context: Context) throws -> UpdateContinuity {
        guard data.count < 1024 else { throw CocoaError(.fileReadCorruptFile) }
        let ticket = try PropertyListDecoder().decode(Ticket.self, from: data)
        guard ticket.key.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
        let directory = context.root.appendingPathComponent(ticket.id.uuidString, isDirectory: true)
        let box = try AES.GCM.SealedBox(combined: readIndex(directory))
        let bytes = try AES.GCM.open(box, using: SymmetricKey(data: ticket.key),
                                     authenticating: Data(ticket.id.uuidString.utf8))
        let index = try PropertyListDecoder().decode(Index.self, from: bytes)
        guard index.application == context.application, index.location == context.location,
              index.source > 0, index.target > index.source else { throw CocoaError(.fileReadCorruptFile) }
        return .init(context: context, directory: directory, ticket: data, index: index)
    }

    // Expiry must be checkable without the encrypted index: the temporary
    // volume may have been cleared while the app was not running.
    private static func currentTicket(_ context: Context) throws -> Data? {
        guard context.defaults.object(forKey: context.preference) != nil else { return nil }
        guard let bytes = context.defaults.data(forKey: context.preference), bytes.count < 1024,
              let ticket = try? PropertyListDecoder().decode(Ticket.self, from: bytes) else {
            context.defaults.removeObject(forKey: context.preference)
            throw CocoaError(.fileReadCorruptFile)
        }
        if try fresh(bootID: ticket.boot, started: ticket.started) { return bytes }
        context.defaults.removeObject(forKey: context.preference)
        let directory = context.root.appendingPathComponent(ticket.id.uuidString, isDirectory: true)
        if (try? checkDirectory(context.root)) != nil, (try? checkDirectory(directory)) != nil {
            try FileManager.default.removeItem(at: directory)
        }
        return nil
    }

    static func prepare(_ model: AppModel, context: Context, target: Int) throws -> UpdateContinuity? {
        let clipboard = try model.shelf.snapshotForUpdate()
        let awake = try model.awake.snapshotForUpdate()
        guard clipboard != nil || awake != nil else { return nil }
        guard target > context.build, try currentTicket(context) == nil else {
            throw CocoaError(.fileWriteFileExists)
        }
        let index = Index(application: context.application, location: context.location,
                          source: context.build, target: target, boot: try boot(),
                          started: mach_continuous_time(), clipboard: clipboard, awake: awake)
        let key = SymmetricKey(size: .bits256)
        let ticket = Ticket(id: UUID(), key: key.withUnsafeBytes { Data($0) }, boot: index.boot, started: index.started)
        let encoder = PropertyListEncoder()
        let token = try encoder.encode(ticket)
        let directory = context.root.appendingPathComponent(ticket.id.uuidString, isDirectory: true)
        guard mkdir(context.root.path, 0o700) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        try checkDirectory(context.root)
        guard mkdir(directory.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let handoff = UpdateContinuity(context: context, directory: directory, ticket: token, index: index)
        do {
            let sealed = try AES.GCM.seal(encoder.encode(index), using: key,
                                          authenticating: Data(ticket.id.uuidString.utf8))
            guard let bytes = sealed.combined, bytes.count <= maximum else { throw CocoaError(.fileWriteUnknown) }
            let file = directory.appendingPathComponent("session")
            try bytes.write(to: file, options: .withoutOverwriting)
            guard chmod(file.path, 0o600) == 0,
                  try load(token, context: context).index.clipboard == clipboard else {
                throw CocoaError(.fileWriteUnknown)
            }
            // A clipboard-only handoff also needs the fallback launcher.
            // This mode never creates a power assertion.
            if !model.testing {
                handoff.bridge = try AwakeUpdateBridge.start(awake, directory: directory)
            }
            return handoff
        } catch {
            handoff.cancel()
            throw error
        }
    }

    /// Publish only after the final AppKit quit request. The outgoing process
    /// continues to own both the clipboard and the assertion until willTerminate.
    func arm(_ model: AppModel) throws {
        guard try Self.fresh(bootID: index.boot, started: index.started), bridge?.confirmed() != false,
              try model.awake.snapshotForUpdate() == index.awake,
              try model.shelf.snapshotForUpdate() == index.clipboard,
              try Self.load(ticket, context: context).index.clipboard == index.clipboard else {
            throw CocoaError(.fileReadCorruptFile)
        }
        context.defaults.set(ticket, forKey: context.preference)
        guard context.defaults.synchronize(), context.defaults.data(forKey: context.preference) == ticket else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func leave(_ model: AppModel) {
        if index.clipboard != nil { model.shelf.relinquishForUpdate() }
    }

    private func clearTicket() throws {
        if context.defaults.data(forKey: context.preference) == ticket {
            context.defaults.removeObject(forKey: context.preference)
            guard context.defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    func cancel() {
        bridge?.cancel()
        bridge = nil
        do {
            try clearTicket()
            try FileManager.default.removeItem(at: directory)
        } catch { ShelfStorage.log.error("Failed to discard a cancelled update handoff") }
    }

    /// Runs before ShelfStorage.reap or the start of recording. A restart of the
    /// same build after installer rollback is also a legitimate recipient.
    @discardableResult static func receive(_ model: AppModel, context: Context) throws -> UpdateContinuity? {
        guard let token = try currentTicket(context) else { return nil }
        // A second installation must neither consume nor invalidate this ticket.
        let handoff = try load(token, context: context)
        let index = handoff.index
        guard try fresh(bootID: index.boot, started: index.started) else {
            handoff.cancel()
            throw CocoaError(.fileReadCorruptFile)
        }
        guard context.build == index.target || context.build == index.source,
              !model.recoveryRequired else { throw CocoaError(.fileReadUnsupportedScheme) }
        return try handoff.claimAvailable(model) ? nil : handoff
    }

    // Receipt of one resource must not depend on the other. The directory
    // and helper survive a transient failure, and successful claims stay live.
    func claimAvailable(_ model: AppModel) throws -> Bool {
        guard try Self.fresh(bootID: index.boot, started: index.started) else {
            model.shelf.awaitingUpdateItems = false
            cancel()
            throw CocoaError(.fileReadCorruptFile)
        }
        if let awake = index.awake, !awakeDone {
            if !model.prefs.isEnabled(.awake) || model.awake.running {
                // A more recent explicit user choice wins.
                awakeDone = true
            } else {
                do {
                    try model.awake.restoreAfterUpdate(awake)
                    awakeDone = true
                } catch { /* retain the bridge while IOPM is unavailable */ }
            }
        }
        if pendingClipboard, let data = index.clipboard {
            if !model.prefs.isEnabled(.shelf) {
                clipboardDone = true
            } else {
                do {
                    try model.shelf.restoreAfterUpdate(data)
                    clipboardDone = true
                } catch { /* a previous owner may still be releasing its directory lock */ }
            }
        }
        model.shelf.awaitingUpdateItems = pendingClipboard
        if pendingClipboard, awakeDone {
            let receipt = directory.appendingPathComponent("awake-received")
            if !FileManager.default.fileExists(atPath: receipt.path) {
                do { try Data().write(to: receipt, options: .withoutOverwriting) }
                catch {
                    // A failed early acknowledgement only prolongs the overlap.
                    // Keep retrying both the receipt and the original clipboard lock.
                    return false
                }
            }
        }
        guard !pendingClipboard, index.awake == nil || awakeDone else { return false }
        try clearTicket()
        try FileManager.default.removeItem(at: directory)
        return true
    }
}
