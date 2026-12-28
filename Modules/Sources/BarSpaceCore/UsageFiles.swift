import Darwin
import Foundation

extension NetworkUsage {
    public static let hostRequest = Notification.Name("app.barspace.mac.usage.foreground")

    /// Agent worker thread only. Closing the GUI (including a crash) releases
    /// the exclusive directory lock. The next owner always reloads from disk.
    public static func waitForWriterExit(in directory: URL) -> Bool {
        let path = UsageFiles.folder(directory).path
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }
}

/// One atomic file per UTC day. The directory lock also excludes a second host
/// with stale in-memory totals. No preferences or live samples share this path.
final class UsageFiles {
    private let root: URL
    private var descriptor: Int32 = -1
    var locked: Bool { descriptor >= 0 }

    static func folder(_ directory: URL) -> URL {
        directory.appendingPathComponent("NetworkUsage", isDirectory: true)
    }
    init(directory: URL) { root = Self.folder(directory) }
    deinit {
        if locked {
            // A concurrent fork may briefly retain the open file description
            // until exec. Surrender the lock explicitly before closing.
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    private func url(_ day: Int) -> URL { root.appendingPathComponent("\(day).json") }

    private func days() throws -> [Int] {
        guard locked else { throw CocoaError(.fileWriteNoPermission) }
        return try FileManager.default.contentsOfDirectory(atPath: root.path).compactMap { name in
            guard name.hasSuffix(".json"), let day = Int(name.dropLast(5)), day >= 0,
                  name == "\(day).json" else { return nil }
            return day
        }.sorted()
    }

    // The clock offset is valid only within one boot. It must survive writer
    // changes, including a handoff while wall time is temporarily incorrect.
    private struct Clock: Codable {
        let boot: String
        let offset: Double
    }
    private var clockURL: URL { root.deletingLastPathComponent().appendingPathComponent("UsageClock.plist") }
    private static let boot: String? = {
        var bytes = [CChar](repeating: 0, count: 64)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0, length == 37 else { return nil }
        return String(decoding: bytes.prefix(36).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()
    func readClock() throws -> Double? {
        guard let boot = Self.boot, FileManager.default.fileExists(atPath: clockURL.path) else { return nil }
        let attrs = try FileManager.default.attributesOfItem(atPath: clockURL.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= 1024 else { throw CocoaError(.fileReadCorruptFile) }
        let value = try PropertyListDecoder().decode(Clock.self, from: Data(contentsOf: clockURL))
        return value.boot == boot && value.offset.isFinite ? value.offset : nil
    }
    func saveClock(_ offset: Double) throws {
        guard let boot = Self.boot else { return }
        let data = try PropertyListEncoder().encode(Clock(boot: boot, offset: offset))
        try data.write(to: clockURL, options: .atomic)
    }

    func load() throws -> [UsageMinute] {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
        let days = try days()
        guard days.count <= 32 else { throw CocoaError(.fileReadCorruptFile) }
        var result = [UsageMinute]()
        for day in days {
            let path = url(day)
            let attrs = try fm.attributesOfItem(atPath: path.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber,
                  size.intValue <= 12 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
            let entries = try JSONDecoder().decode([UsageMinute].self, from: Data(contentsOf: path))
            guard !entries.isEmpty, entries.count <= 86_400 else { throw CocoaError(.fileReadCorruptFile) }
            var remaining = UsageMinute.limit
            for entry in entries {
                guard entry.valid, entry.midnight == day, entry.start >= (result.last?.end ?? 0) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if entry.start >= (result.last?.boundary ?? 0) { remaining = UsageMinute.limit }
                guard entry.up + entry.down <= remaining else { throw CocoaError(.fileReadCorruptFile) }
                remaining -= entry.up + entry.down
                result.append(entry)
            }
        }
        return result
    }

    func save(_ entries: [UsageMinute], day: Int) throws {
        guard locked else { throw CocoaError(.fileWriteNoPermission) }
        if entries.isEmpty {
            if unlink(url(day).path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
        } else {
            try JSONEncoder().encode(entries).write(to: url(day), options: .atomic)
        }
    }

    func clear() throws {
        for day in try days() { try save([], day: day) }
        if unlink(clockURL.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    }
}
