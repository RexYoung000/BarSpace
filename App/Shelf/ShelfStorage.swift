import Foundation
import Darwin
import CryptoKit
import os

/// Each process owns a private session. A live lock also protects other running builds.
final class ShelfStorage: Sendable {
    static let log = Logger(subsystem: "app.barspace.mac", category: "clipboard")
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("app.barspace.mac.clipboard-v1", isDirectory: true)
    let directory: URL
    private let lock: OSAllocatedUnfairLock<Int32?>

    // The host holds the index. Only its digest and a short recovery lease
    // live on the locked inode. A cancelled update still uses normal cleanup.
    private static let attribute = "app.barspace.mac.clipboard-update"
    private struct Lease: Codable {
        let boot: UUID
        let created: UInt64
        let digest: Data
    }

    private static func currentBoot() throws -> UUID {
        var bytes = [UInt8](repeating: 0, count: 64)
        var count = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &count, nil, 0) == 0, count == 37,
              let boot = UUID(uuidString: String(decoding: bytes.prefix(36), as: UTF8.self))
        else { throw ShelfIssue.storage }
        return boot
    }

    struct Session: Codable {
        let id: UUID
        let user: uid_t
        let device: dev_t
        let inode: ino_t
    }

    private static func lease(_ fd: Int32, now: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) throws -> Lease? {
        var bytes = Data(count: 512)
        let count = bytes.withUnsafeMutableBytes {
            fgetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
        }
        // A transient read failure is not evidence that the session is abandoned.
        guard count >= 0 || errno == ENOATTR else { throw ShelfIssue.storage }
        guard count > 0, let lease = try? PropertyListDecoder().decode(Lease.self, from: bytes.prefix(count)),
              lease.boot == (try currentBoot()), now >= lease.created,
              now - lease.created <= 240_000_000_000 else { return nil }
        return lease
    }

    func identify() throws -> Session {
        try lock.withLock { fd in
            var info = stat(), current = stat()
            guard let fd, fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                  lstat(directory.path, &current) == 0, info.st_dev == current.st_dev, info.st_ino == current.st_ino,
                  let id = UUID(uuidString: directory.lastPathComponent) else { throw ShelfIssue.storage }
            return Session(id: id, user: info.st_uid, device: info.st_dev, inode: info.st_ino)
        }
    }

    func prepareForUpdate(_ data: Data) throws {
        let lease = Lease(boot: try Self.currentBoot(), created: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW),
                          digest: Data(SHA256.hash(data: data)))
        let bytes = try PropertyListEncoder().encode(lease)
        try lock.withLock { fd in
            guard let fd, bytes.withUnsafeBytes({
                fsetxattr(fd, Self.attribute, $0.baseAddress, $0.count, 0, 0)
            }) == 0 else { throw ShelfIssue.storage }
        }
    }

    func relinquish() {
        lock.withLock { fd in
            if let fd {
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
            fd = nil
        }
    }

    // No owning object is created until the whole index passes validation.
    init(claiming session: Session, index: Data, validate: (URL) throws -> Void) throws {
        guard session.user == geteuid() else { throw ShelfIssue.storage }
        let parent = try Self.prepare()
        defer { close(parent) }
        let url = Self.root.appendingPathComponent(session.id.uuidString, isDirectory: true)
        let fd = try Self.locked(url)
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == session.device, info.st_ino == session.inode,
                  try Self.lease(fd)?.digest == Data(SHA256.hash(data: index)) else {
                throw ShelfIssue.storage
            }
            try validate(url)
            guard fremovexattr(fd, Self.attribute, 0) == 0 else { throw ShelfIssue.storage }
        } catch {
            close(fd)
            throw error
        }
        directory = url
        lock = OSAllocatedUnfairLock(initialState: fd)
    }

    // Only a single regular file below a private UUID folder can be deleted
    // by a restored entry. Check the folder itself without following links.
    static func validate(_ file: ShelfItem.FileReference, in directory: URL) throws {
        let url = file.url
        let folder = url.deletingLastPathComponent()
        let name = folder.lastPathComponent
        let leaf = url.lastPathComponent
        let expected = directory.appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(leaf, isDirectory: false)
        var info = stat()
        guard UUID(uuidString: name)?.uuidString == name,
              !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("/"), !leaf.utf8.contains(0),
              url.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8),
              lstat(folder.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0,
              lstat(url.path, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, file.matches(info), access(url.path, R_OK) == 0
        else { throw ShelfIssue.storage }
    }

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

    static func reap(only session: UUID? = nil, now: UInt64? = nil) throws {
        let parent = try prepare()
        defer { close(parent) }
        let names = try session.map { [$0.uuidString] } ?? FileManager.default.contentsOfDirectory(atPath: root.path)
        for name in names {
            guard UUID(uuidString: name)?.uuidString == name else { continue }
            let path = root.appendingPathComponent(name, isDirectory: true)
            guard let fd = try? locked(path) else { continue }
            defer { close(fd) }
            guard try lease(fd, now: now ?? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) == nil else { continue }
            try FileManager.default.removeItem(at: path)
        }
    }

    init() throws {
        let parent = try Self.prepare()
        defer { close(parent) }
        directory = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw ShelfIssue.storage }
        lock = OSAllocatedUnfairLock(initialState: try Self.locked(directory))
    }

    deinit {
        guard let fd = lock.withLock({ $0 }) else { return }
        defer { close(fd) }
        let parent = open(Self.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        var held = stat(), current = stat()
        let name = directory.lastPathComponent
        guard fstat(fd, &held) == 0, fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else { return }
        Self.remove(name, from: parent)
    }

    private static func remove(_ name: String, from fd: Int32) {
        if removefileat(fd, name, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) != 0, errno != ENOENT {
            log.error("Failed to remove a temporary clipboard payload")
        }
    }

    // Never use a decoded absolute path as a recursive deletion target.
    func discard(_ folder: URL) {
        let name = folder.lastPathComponent
        guard UUID(uuidString: name)?.uuidString == name,
              folder.path == directory.appendingPathComponent(name).path else { return }
        lock.withLock { fd in
            if let fd { Self.remove(name, from: fd) }
        }
    }

    func allocate(_ name: String) throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try lock.withLock { fd in
            guard let fd, mkdirat(fd, folder.lastPathComponent, 0o700) == 0 else { throw ShelfIssue.storage }
        }
        return folder.appendingPathComponent(name, isDirectory: false)
    }

    static func owns(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/")
    }

    struct Payload: Sendable, Codable {
        var url: URL { identity.url }
        var size: Int { identity.size }
        let digest: Data
        let identity: ShelfItem.FileReference

        func read(verify: Bool = true) throws -> Data {
            guard identity.available else { throw ShelfIssue.storage }
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.count == size, !verify || SHA256.hash(data: data).elementsEqual(digest) else { throw ShelfIssue.storage }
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
            return Payload(digest: Data(digest), identity: file)
        } catch {
            discard(location.deletingLastPathComponent())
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
        defer { if !completed { discard(to.deletingLastPathComponent()) } }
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
