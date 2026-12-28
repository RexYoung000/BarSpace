import Foundation
import Darwin

/// Capture the relative order of shares before any provider, lock or retry work.
/// The monotonic counter spans sleep. The boot time separates reboots without
/// recording a hardware identifier, pasteboard contents or a source application.
public struct TransferIntent: Codable, Sendable {
    let id: UUID
    let tick: UInt64
    let boot: Int64
    public let clipboardChange: Int

    public init(clipboardChange: Int) {
        var bootTime = timeval()
        var count = MemoryLayout<timeval>.size
        let result = sysctlbyname("kern.boottime", &bootTime, &count, nil, 0)
        boot = result == 0 ? Int64(bootTime.tv_sec) : 0
        tick = mach_continuous_time()
        id = UUID()
        self.clipboardChange = clipboardChange
    }

    func precedes(_ other: Self) -> Bool {
        guard id != other.id else { return false }
        // A new boot cannot have an old extension instance still running.
        if boot != 0 && other.boot != 0 && abs(Double(boot) - Double(other.boot)) > 2 { return false }
        return tick <= other.tick
    }
}

public struct PreparedTransfer: Sendable {
    public let ticket: TransferTicket
    public let archive: URL
}

public struct TransferSummary: Sendable, Equatable {
    public var count = 0
    public var bytes: Int64 = 0
    public var protectedCount = 0
    public var unconfirmedCount = 0
    public var nextExpiry: Date?
    public init() {}
}

public struct TransferEvent: Codable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var succeeded: Bool
    public init(id: UUID, date: Date, succeeded: Bool) {
        self.id = id
        self.date = date
        self.succeeded = succeeded
    }
}

/// Host and extension use a short advisory lock to serialize publications, settings and cleanup.
/// File import and ZIP validation never hold it. A later ticket invalidates an earlier import.
public struct TransferStore: Sendable {
    public let root: URL
    public var eventsURL: URL { root.appendingPathComponent("Events", isDirectory: true) }
    private var items: URL { root.appendingPathComponent("Items", isDirectory: true) }
    private var pending: URL { root.appendingPathComponent("Incoming", isDirectory: true) }
    private var tokenFile: URL { root.appendingPathComponent("request") }
    private var preferences: URL { root.appendingPathComponent("options.json") }
    private var eventFile: URL { eventsURL.appendingPathComponent("last.json") }
    private var fm: FileManager { FileManager.default }

    private struct Publication: Codable {
        let intent: TransferIntent
        let ticket: UUID
    }

    private func publication() throws -> Publication? {
        var info = stat()
        guard lstat(tokenFile.path, &info) == 0 else {
            guard errno == ENOENT else { throw TransferError.unavailable }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 2048,
              let record = try StorageDirectory(root).record(Publication.self, named: "request")?.0 else {
            throw TransferError.unavailable
        }
        return record
    }

    private func record(_ intent: TransferIntent, ticket: UUID) throws {
        let stamp = Publication(intent: intent, ticket: ticket)
        try JSONEncoder().encode(stamp).write(to: tokenFile, options: .atomic)
    }

    private struct Receipt: Codable {
        var id: UUID
        var date: Date
        var change: Int
        var size: Int64
        var file: StoredIdentity
    }

    public init(root: URL) throws {
        guard root.isFileURL else { throw TransferError.unavailable }
        self.root = root.standardizedFileURL
        do {
            for url in [self.root, items, pending, eventsURL] {
                try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                guard Self.isDirectory(url) else { throw TransferError.unavailable }
            }
        } catch { throw TransferError.unavailable }
    }

    /// Both processes must be signed by the same team. A non-nil container URL alone
    /// is not proof that this process is entitled to write to the shared directory.
    public static func appGroup(_ identifier: String) throws -> Self {
        guard !identifier.isEmpty, !identifier.contains("$"),
              let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
        else { throw TransferError.unavailable }
        // The host reads options on open and the extension validates them within
        // begin(). A separate lock here would race an ordinary maintenance pass.
        return try Self(root: group.appendingPathComponent("BarSpace/Transfers", isDirectory: true))
    }

    private static func isDirectory(_ path: URL) -> Bool {
        var info = stat()
        return lstat(path.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        guard Self.isDirectory(root), Self.isDirectory(items), Self.isDirectory(pending), Self.isDirectory(eventsURL)
        else { throw TransferError.unavailable }
        let path = root.appendingPathComponent("publication.lock")
        let fd = Darwin.open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TransferError.unavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw TransferError.storageBusy }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }

    private func readOptions() throws -> TransferOptions {
        guard fm.fileExists(atPath: preferences.path) else { return .init() }
        do {
            let opt = try JSONDecoder().decode(TransferOptions.self, from: Data(contentsOf: preferences))
            return TransferOptions(enabled: opt.enabled, retentionHours: opt.retentionHours)
        } catch { throw TransferError.unavailable }
    }
    public func options() throws -> TransferOptions { try locked { try readOptions() } }

    /// Skip all pasteboard inspection when there has never been a publication.
    public func hasPublishedItems() throws -> Bool {
        try locked {
            guard let dir = try StorageDirectory(root).folder("Items") else { throw TransferError.unavailable }
            return try dir.entries().contains { UUID(uuidString: $0) != nil }
        }
    }

    public func configure(_ options: TransferOptions) throws {
        try locked {
            if !options.enabled {
                // Revoke older requests even if the user immediately re-enables
                // the plugin. Never recursively delete a path in the settings directory.
                _ = try publication()
                try record(TransferIntent(clipboardChange: Int.min), ticket: UUID())
            }
            let safe = TransferOptions(enabled: options.enabled, retentionHours: options.retentionHours)
            try JSONEncoder().encode(safe).write(to: preferences, options: .atomic)
        }
    }

    public func begin(clipboardChange: Int) throws -> TransferTicket {
        try begin(intent: TransferIntent(clipboardChange: clipboardChange))
    }

    public func begin(intent: TransferIntent) throws -> TransferTicket {
        try locked {
            guard try readOptions().enabled else { throw TransferError.disabled }
            if let latest = try publication(), intent.precedes(latest.intent) { throw TransferError.superseded }
            let id = UUID()
            let directory = pending.appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                try StagingManifest(id: id, created: Date()).write(at: directory)
                try record(intent, ticket: id)
            } catch {
                _ = unlink(directory.appendingPathComponent(StagingManifest.file).path)
                _ = rmdir(directory.path)
                throw TransferError.writeFailed
            }
            return TransferTicket(id: id, initialChange: intent.clipboardChange, staging: directory)
        }
    }

    private func owns(_ ticket: TransferTicket) -> Bool {
        let expected = pending.appendingPathComponent(ticket.id.uuidString, isDirectory: true)
        return ticket.staging.standardizedFileURL.path == expected.path && Self.isDirectory(expected)
    }

    public func prepare(_ ticket: TransferTicket, files: [StagedAttachment]) throws -> PreparedTransfer {
        guard owns(ticket) else { throw TransferError.unavailable }
        guard !files.isEmpty else { throw TransferError.noItems }
        guard files.allSatisfy({ $0.url.deletingLastPathComponent().path == ticket.staging.path }) else {
            throw TransferError.unreadable
        }
        let output = ticket.staging.appendingPathComponent("Output", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url: URL
        if files.count == 1, let file = files.first, file.isZip {
            let name = file.name.lowercased().hasSuffix(".zip") ? file.name : file.name + ".zip"
            url = output.appendingPathComponent(name)
            try ticket.prepareMove(file.url)
            try fm.moveItem(at: file.url, to: url)
        } else {
            url = output.appendingPathComponent(PendingWrite.archiveName)
            // A valid outer directory does not repair a corrupt archive supplied
            // alongside text or other attachments. Validate inputs under one budget.
            var remaining = Archive.expandedLimit
            for part in files where part.isZip {
                remaining -= try Archive.validate(part.url, maxExpanded: remaining)
            }
            try Archive.write(files, to: url, ticket: ticket)
            try ticket.record(url, output: true)
        }
        try Archive.validate(url)
        return PreparedTransfer(ticket: ticket, archive: url)
    }

    /// Called on the clipboard's owner thread. Publish the URL only after all filesystem
    /// operations that could invalidate it have succeeded. If receipt finalization fails,
    /// keep the previous "unknown" change count to protect the live file.
    @discardableResult
    public func commit(_ prepared: PreparedTransfer, now: Date = Date(),
                       currentChange: () -> Int, publish: (URL) throws -> Int) throws -> URL {
        defer { discard(prepared.ticket) }
        return try commitOnce(prepared, now: now, currentChange: currentChange, publish: publish)
    }

    /// The async sharing path can briefly wait for a lock without re-importing
    /// attachments. Its caller owns the staging directory through all attempts.
    func commitOnce(_ prepared: PreparedTransfer, now: Date = Date(),
                    currentChange: () -> Int, publish: (URL) throws -> Int) throws -> URL {
        let ticket = prepared.ticket
        return try locked {
            guard try readOptions().enabled else { throw TransferError.disabled }
            guard owns(ticket), !Task.isCancelled else { throw TransferError.cancelled }
            guard try publication()?.ticket == ticket.id,
                  currentChange() == ticket.initialChange else { throw TransferError.superseded }
            let source = ticket.staging.appendingPathComponent("Output", isDirectory: true)
            guard prepared.archive.deletingLastPathComponent().path == source.path,
                  Self.isDirectory(source) else { throw TransferError.unavailable }
            let fd = try Archive.readDescriptor(prepared.archive)
            defer { close(fd) }
            let stamp = try StoredIdentity.file(prepared.archive)
            guard let current = try StorageDirectory(ticket.staging).record(StagingManifest.self,
                    named: StagingManifest.file)?.0, current.output == stamp else { throw TransferError.unreadable }
            var receipt = Receipt(id: ticket.id, date: now, change: -1, size: try Archive.size(fd), file: stamp)
            let directory = items.appendingPathComponent(ticket.id.uuidString, isDirectory: true)
            let name = prepared.archive.lastPathComponent
            let final = directory.appendingPathComponent(name)
            let record = "receipt.json"
            try JSONEncoder().encode(receipt).write(to: source.appendingPathComponent(record), options: .atomic)
            try fm.moveItem(at: source, to: directory)
            do {
                guard !Task.isCancelled else { throw TransferError.cancelled }
                guard currentChange() == ticket.initialChange else { throw TransferError.superseded }
                receipt.change = try publish(final)
            } catch {
                if let parent = try? StorageDirectory(root).folder("Items") {
                    try? removePublished(ticket.id, parent: parent, expected: receipt.file)
                }
                throw error
            }
            try? JSONEncoder().encode(receipt).write(to: directory.appendingPathComponent(record), options: .atomic)
            signal(.init(id: ticket.id, date: now, succeeded: true))
            return final
        }
    }

    public func discard(_ ticket: TransferTicket) {
        ticket.lifetime.end()
        if owns(ticket), let parent = try? StorageDirectory(root).folder("Incoming") {
            try? StagingManifest.clear(id: ticket.id, from: parent)
        }
    }

    public func noteFailure(_ ticket: TransferTicket?) {
        if let ticket { discard(ticket) }
        try? locked {
            if let ticket, try publication()?.ticket != ticket.id { return }
            signal(.init(id: ticket?.id ?? UUID(), date: Date(), succeeded: false))
        }
    }

    private func signal(_ event: TransferEvent) {
        try? JSONEncoder().encode(event).write(to: eventFile, options: .atomic)
    }
    public func lastEvent() -> TransferEvent? {
        guard let data = try? Data(contentsOf: eventFile) else { return nil }
        return try? JSONDecoder().decode(TransferEvent.self, from: data)
    }

    private func removePublished(_ id: UUID, parent: StorageDirectory, expected: StoredIdentity,
                                 confirm: () throws -> Void = {}) throws {
        guard let dir = parent.folder(id.uuidString),
              let (entry, receipt) = dir.record(Receipt.self, named: "receipt.json"),
              entry.id == id, entry.file == expected else { return }
        try dir.removeFiles([entry.file], beforeRemoval: confirm)
        try dir.removeFiles([receipt])
        try parent.removeEmptyFolder(id.uuidString, matching: dir)
    }

    /// A user can copy an old file again, creating a new generation with the same URL.
    /// When the board offers an unidentified file, retain expired candidates until the
    /// next known replacement. No file URLs or other applications' payloads are read.
    public func maintain(currentChange: Int, mayContainFile: Bool = true, now: Date = Date(),
                         confirmChange: (() -> Int)? = nil) throws -> TransferSummary {
        try locked {
            var total = TransferSummary()
            let ttl = TimeInterval(try readOptions().retentionHours * 3600)
            let top = try StorageDirectory(root)
            guard let published = top.folder("Items"), let incoming = top.folder("Incoming") else {
                throw TransferError.unavailable
            }
            var records: [Receipt] = []
            for name in try published.entries() {
                guard let id = UUID(uuidString: name), let dir = published.folder(name),
                      let (receipt, _) = dir.record(Receipt.self, named: "receipt.json"), receipt.id == id else { continue }
                records.append(receipt)
            }
            let knownCurrent = records.contains { $0.change == currentChange && $0.change >= 0 }
            for receipt in records {
                let expiration = receipt.date.addingTimeInterval(ttl)
                let held = receipt.change == currentChange || (mayContainFile && !knownCurrent)
                if !held && now >= expiration {
                    try removePublished(receipt.id, parent: published, expected: receipt.file) {
                        if let confirmChange, confirmChange() != currentChange { throw TransferError.superseded }
                    }
                } else {
                    total.count += 1
                    if held { total.protectedCount += 1 }
                    if receipt.change == -1 { total.unconfirmedCount += 1 }
                    if expiration > now { total.nextExpiry = min(expiration, total.nextExpiry ?? .distantFuture) }
                    total.bytes += min(max(0, receipt.size), Int64.max - total.bytes)
                }
            }
            for name in try incoming.entries() {
                guard let id = UUID(uuidString: name) else { continue }
                try StagingManifest.clear(id: id, from: incoming, expiresBefore: now.addingTimeInterval(-86_400))
            }
            return total
        }
    }
}

/// Independent of publication.lock. Multiple imports may overlap. Installation
/// needs exclusive access until the host process exits, including after a crash.
public final class TransferLease: Sendable {
    private let fd: Int32
    fileprivate init(root: URL, exclusive: Bool) throws {
        let fd = Darwin.open(root.appendingPathComponent("upgrade.lock").path,
                             O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TransferError.unavailable }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            close(fd)
            throw TransferError.storageBusy
        }
        self.fd = fd
    }
    deinit {
        // Release immediately even while a concurrently spawned process is
        // between fork and exec and still has a copy of this file description.
        _ = flock(fd, LOCK_UN)
        close(fd)
    }
}

extension TransferStore {
    public func reserveUpdate() throws -> TransferLease { try TransferLease(root: root, exclusive: true) }
    func reserveCopy() throws -> TransferLease { try TransferLease(root: root, exclusive: false) }
}
