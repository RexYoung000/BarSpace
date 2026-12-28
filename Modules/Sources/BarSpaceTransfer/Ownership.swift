import Darwin
import Foundation

/// Only regular files previously recorded by this app may be unlinked. Names are
/// not needed in the manifest, and a renamed or unrelated neighbour never inherits ownership.
struct StoredIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let created: Int64
    let nanos: Int64
    let modified: Int64
    let modifiedNanos: Int64
    let size: Int64

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        created = Int64(info.st_birthtimespec.tv_sec)
        nanos = Int64(info.st_birthtimespec.tv_nsec)
        modified = Int64(info.st_mtimespec.tv_sec)
        modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
        size = info.st_size
    }
    func sameCreation(as other: Self) -> Bool {
        device == other.device && inode == other.inode && created == other.created && nanos == other.nanos
    }

    static func file(_ url: URL) throws -> StoredIdentity {
        let fd = try Archive.readDescriptor(url)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw TransferError.unavailable }
        return Self(info)
    }
}

/// All maintenance runs relative to verified directory handles. Do not resolve
/// symlinks during enumeration or recursively remove a URL supplied by a directory listing.
final class StorageDirectory {
    private let descriptor: Int32
    let identity: StoredIdentity

    init(_ path: URL) throws {
        descriptor = open(path.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            throw TransferError.unavailable
        }
        identity = StoredIdentity(info)
    }

    private init?(parent: Int32, name: String) {
        guard Self.component(name) else { return nil }
        descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            return nil
        }
        identity = StoredIdentity(info)
    }
    deinit { close(descriptor) }

    private static func component(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    func folder(_ name: String) -> StorageDirectory? { StorageDirectory(parent: descriptor, name: name) }

    func entries() throws -> [String] {
        let handle = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw TransferError.unavailable }
        guard let stream = fdopendir(handle) else { close(handle); throw TransferError.unavailable }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let node = readdir(stream) else {
                guard errno == 0 else { throw TransferError.unavailable }
                break
            }
            let name = withUnsafeBytes(of: node.pointee.d_name) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
            }
            if let name, Self.component(name) { names.append(name) }
        }
        return names
    }

    private func identity(_ name: String) -> StoredIdentity? {
        guard Self.component(name) else { return nil }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        return StoredIdentity(info)
    }

    func record<T: Decodable>(_ type: T.Type, named name: String) -> (T, StoredIdentity)? {
        guard let expected = identity(name), expected.size > 0, expected.size <= 2_097_152 else { return nil }
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, StoredIdentity(info) == expected,
              let bytes = try? handle.read(upToCount: Int(expected.size)), bytes.count == expected.size,
              let value = try? JSONDecoder().decode(type, from: bytes) else { return nil }
        return (value, expected)
    }

    /// Only unlink a file when it still has the recorded identity. A nonempty
    /// directory and any unrecognized items are left for the user.
    func removeFiles(_ owned: [StoredIdentity], beforeRemoval: () throws -> Void = {}) throws {
        if owned.isEmpty { return }
        for name in try entries() {
            guard let found = identity(name), owned.contains(found) else { continue }
            // The callback can wait on the pasteboard owner. The same filename
            // might now refer to someone else's replacement. Check it last.
            try beforeRemoval()
            guard identity(name) == found else { continue }
            if unlinkat(descriptor, name, 0) != 0 && errno != ENOENT { throw TransferError.writeFailed }
        }
    }
    /// Only a known in-progress file may change size between recording and recovery.
    /// Require both the exact generated name and the original file's creation identity.
    func removePartial(_ pending: PendingWrite, beforeRecheck: () throws -> Void = {}) throws {
        guard pending.validName, pending.created.size == 0,
              let current = identity(pending.name), current.sameCreation(as: pending.created) else { return }
        try beforeRecheck()
        guard let latest = identity(pending.name), latest.sameCreation(as: pending.created) else { return }
        // Cancellation can overlap a writer's last chunk. Leave the journal in
        // place when our own inode is changing, so another pass can finish safely.
        guard latest == current else { throw TransferError.storageBusy }
        if unlinkat(descriptor, pending.name, 0) != 0 && errno != ENOENT { throw TransferError.writeFailed }
    }

    func removeEmptyFolder(_ name: String, matching child: StorageDirectory) throws {
        guard let current = folder(name), current.identity.inode == child.identity.inode,
              current.identity.device == child.identity.device else { return }
        if unlinkat(descriptor, name, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY && errno != ENOENT {
            throw TransferError.writeFailed
        }
    }
}

struct PendingWrite: Codable, Sendable {
    // Staged attachments have UUID names. A newly assembled ZIP uses a constant
    // internal name. Never put a sender-provided filename into this journal.
    static let archiveName = "聊天记录.zip"
    let name: String
    let created: StoredIdentity
    let output: Bool
    var validName: Bool {
        output ? name == Self.archiveName : UUID(uuidString: name)?.uuidString == name
    }
}

struct StagingManifest: Codable, Sendable {
    static let file = ".barspace-incoming"
    let id: UUID
    let created: Date
    var attachments: [StoredIdentity] = []
    var output: StoredIdentity?
    var writing: [PendingWrite]?

    func write(at directory: URL) throws {
        do { try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.file), options: .atomic) }
        catch { throw TransferError.writeFailed }
    }

    static func clear(id: UUID, from incoming: StorageDirectory, expiresBefore date: Date? = nil,
                      beforePartialRecheck: () throws -> Void = {}) throws {
        guard let dir = incoming.folder(id.uuidString),
              let (manifest, stamp) = dir.record(Self.self, named: Self.file), manifest.id == id,
              date.map({ manifest.created < $0 }) ?? true else { return }
        for pending in manifest.writing ?? [] where !pending.output {
            try dir.removePartial(pending, beforeRecheck: beforePartialRecheck)
        }
        if let output = dir.folder("Output") {
            for pending in manifest.writing ?? [] where pending.output {
                try output.removePartial(pending, beforeRecheck: beforePartialRecheck)
            }
            if let owned = manifest.output { try output.removeFiles([owned]) }
            try dir.removeEmptyFolder("Output", matching: output)
        }
        try dir.removeFiles(manifest.attachments)
        try dir.removeFiles([stamp])
        try incoming.removeEmptyFolder(id.uuidString, matching: dir)
    }
}

extension TransferTicket {
    private func updateManifest(_ change: (inout StagingManifest) throws -> Void) throws {
        try lifetime.whileOpen {
            let folder = try StorageDirectory(staging)
            guard var manifest = folder.record(StagingManifest.self, named: StagingManifest.file)?.0,
                  manifest.id == id else { throw TransferError.unavailable }
            try change(&manifest)
            try manifest.write(at: staging)
        }
    }

    /// Nobody writes an attachment byte or ZIP header before its recovery record
    /// has been saved. Interruption before this point can leave at most an empty file.
    package func openTrackedFile(_ url: URL, output: Bool = false) throws -> Int32 {
        let parent = output ? staging.appendingPathComponent("Output", isDirectory: true) : staging
        guard url.deletingLastPathComponent().path == parent.path else { throw TransferError.unavailable }
        let fd = try Archive.newFile(url)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw TransferError.unavailable
        }
        let pending = PendingWrite(name: url.lastPathComponent, created: StoredIdentity(info), output: output)
        do {
            guard pending.validName else { throw TransferError.unavailable }
            try updateManifest {
                var entries = $0.writing ?? []
                entries.append(pending)
                $0.writing = entries
            }
            return fd
        } catch {
            close(fd)
            try? StorageDirectory(parent).removePartial(pending)
            throw error
        }
    }

    func record(_ path: URL, output: Bool = false) throws {
        try updateManifest { manifest in
            let stamp = try StoredIdentity.file(path)
            guard var work = manifest.writing, let index = work.firstIndex(where: {
                $0.output == output && $0.name == path.lastPathComponent && $0.created.sameCreation(as: stamp)
            }) else { throw TransferError.unreadable }
            work.remove(at: index)
            manifest.writing = work.isEmpty ? nil : work
            if output { manifest.output = stamp }
            else { manifest.attachments.append(stamp) }
        }
    }

    /// The original ZIP already has a complete identity. Record both possible
    /// locations before the same-volume rename, then either crash point is covered.
    package func prepareMove(_ file: URL) throws {
        try updateManifest { manifest in
            let stamp = try StoredIdentity.file(file)
            guard manifest.attachments.contains(stamp) else { throw TransferError.unreadable }
            manifest.output = stamp
        }
    }
}
