import Foundation
import Darwin
import CryptoKit
import OSLog

/// Each process owns a private session. A live lock also protects other running builds.
final class ShelfStorage: Sendable {
    static let log = Logger(subsystem: "app.barspace.mac", category: "clipboard")
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("app.barspace.mac.clipboard-v1", isDirectory: true)
    let directory: URL
    private let lock: Int32

    private static func locked(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ShelfIssue.storage }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ShelfIssue.storage
        }
        return fd
    }

    private static func prepare() throws -> Int32 {
        guard mkdir(root.path, 0o700) == 0 || errno == EEXIST else { throw ShelfIssue.storage }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ShelfIssue.storage }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX) == 0 else {
            close(fd)
            throw ShelfIssue.storage
        }
        return fd
    }

    static func reap() throws {
        let parent = try prepare()
        defer { close(parent) }
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
            guard UUID(uuidString: name)?.uuidString == name else { continue }
            let path = root.appendingPathComponent(name, isDirectory: true)
            guard let fd = try? locked(path) else { continue }
            defer { close(fd) }
            try FileManager.default.removeItem(at: path)
        }
    }

    init() throws {
        let parent = try Self.prepare()
        defer { close(parent) }
        directory = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw ShelfIssue.storage }
        lock = try Self.locked(directory)
    }

    deinit {
        Self.discard(directory)
        close(lock)
    }

    static func discard(_ folder: URL) {
        do { try FileManager.default.removeItem(at: folder) }
        catch CocoaError.fileNoSuchFile {}
        catch { log.error("Failed to remove a temporary clipboard payload") }
    }

    func allocate(_ name: String) throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw ShelfIssue.storage }
        return folder.appendingPathComponent(name, isDirectory: false)
    }

    static func owns(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/")
    }

    struct Payload: Sendable {
        let url: URL
        let size: Int
        let digest: SHA256.Digest

        let identity: ShelfItem.FileReference

        func read(verify: Bool = true) throws -> Data {
            guard identity.available else { throw ShelfIssue.storage }
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.count == size, !verify || SHA256.hash(data: data) == digest else { throw ShelfIssue.storage }
            return data
        }
    }

    func save(_ data: Data) throws -> Payload {
        let location = try allocate("contents")
        do {
            try Task.checkCancellation()
            let digest = SHA256.hash(data: data)
            try Task.checkCancellation()
            try data.write(to: location, options: .withoutOverwriting)
            guard let file = ShelfItem.FileReference(location) else { throw ShelfIssue.storage }
            return Payload(url: location, size: data.count, digest: digest, identity: file)
        } catch {
            Self.discard(location.deletingLastPathComponent())
            throw error
        }
    }

    /// The descriptor pins the actual source inode. Never follow a replacement link.
    func copy(_ source: ShelfItem.FileReference, limit: Int,
              progress: @Sendable (Double) async -> Void) async throws -> ShelfItem.FileReference {
        guard !source.url.hasDirectoryPath else { throw ShelfIssue.directory }
        let fd = open(source.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ShelfIssue.file }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, source.matches(info) else {
            throw ShelfIssue.file
        }
        guard source.size <= limit else { throw ShelfIssue.totalSize }
        let to = try allocate(source.url.lastPathComponent)
        var completed = false
        defer { if !completed { Self.discard(to.deletingLastPathComponent()) } }
        let target = open(to.path, O_EXCL | O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard target >= 0 else { throw ShelfIssue.storage }
        let output = FileHandle(fileDescriptor: target, closeOnDealloc: true)
        var copied = 0
        var last = ContinuousClock.now
        while copied < source.size {
            try Task.checkCancellation()
            let count = min(1_048_576, source.size - copied)
            let data = try autoreleasepool { try input.read(upToCount: count) }
            guard let data, !data.isEmpty else { throw ShelfIssue.file }
            try output.write(contentsOf: data)
            copied += data.count
            if ContinuousClock.now - last > .milliseconds(80) {
                await progress(Double(copied) / Double(source.size))
                last = .now
            }
        }
        try Task.checkCancellation()
        guard fcopyfile(fd, target, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 else { throw ShelfIssue.storage }
        try output.close()
        guard fstat(fd, &info) == 0, source.matches(info),
              let copy = ShelfItem.FileReference(to), copy.size == source.size else { throw ShelfIssue.file }
        completed = true
        return copy
    }
}
