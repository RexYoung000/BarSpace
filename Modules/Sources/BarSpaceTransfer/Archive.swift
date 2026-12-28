import ArchiveIO
import Darwin
import Foundation

/// A received attachment always lives in the current ticket's staging area.
/// The display name never determines its storage location.
public struct StagedAttachment: Sendable {
    public let url: URL
    public let name: String
    public let isZip: Bool
}

/// NSItemProvider callbacks need an explicit signal because they do not inherit
/// the request's Task cancellation. Never wait for a file copy under this lock.
final class ImportLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var cancelled: Bool { lock.withLock { stopped } }
    func end() { lock.withLock { stopped = true } }
    func whileOpen(_ operation: () throws -> Void) throws {
        try lock.withLock {
            guard !stopped else { throw TransferError.cancelled }
            try operation()
        }
    }
}

public struct TransferTicket: Sendable {
    public let id: UUID
    public let initialChange: Int
    package let staging: URL
    let lifetime = ImportLifetime()

    public func stage(file source: URL, suggestedName: String? = nil, zipType: Bool = false) throws -> StagedAttachment {
        guard !lifetime.cancelled, !Task.isCancelled else { throw TransferError.cancelled }
        guard source.isFileURL else { throw TransferError.unreadable }
        let name = Archive.sanitize(suggestedName ?? source.lastPathComponent)
        let destination = staging.appendingPathComponent(UUID().uuidString)
        do {
            let sourceFD = try Archive.readDescriptor(source)
            defer { close(sourceFD) }
            let output = try openTrackedFile(destination)
            var openDescriptor = true
            defer { if openDescriptor { close(output) } }
            var copied = 0 as Int64
            let original = try Archive.size(sourceFD)
            guard original <= Archive.expandedLimit else { throw TransferError.tooLarge }
            let chunkSize = 128 * 1024
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                guard !Task.isCancelled, !lifetime.cancelled else { throw TransferError.cancelled }
                let n = Darwin.read(sourceFD, buffer, chunkSize)
                if n == 0 { break }
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw TransferError.unreadable }
                var offset = 0
                while offset < n {
                    let written = Darwin.write(output, buffer.advanced(by: offset), n - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw Archive.error(errno) }
                    offset += written
                }
                copied += Int64(n)
                if copied > original { throw TransferError.unreadable }
            }
            guard copied == original, try Archive.size(sourceFD) == copied else { throw TransferError.unreadable }
            openDescriptor = false
            guard close(output) == 0 else { throw Archive.error(errno) }
            try record(destination)
            let compressed = zipType || source.pathExtension.lowercased() == "zip"
                || name.lowercased().hasSuffix(".zip") || Archive.genericZip(destination, name: name)
            return StagedAttachment(url: destination, name: name, isZip: compressed)
        } catch {
            if lifetime.cancelled { _ = rmdir(staging.path) }
            throw error
        }
    }

    public func stage(data: Data, name: String, zipType: Bool = false) throws -> StagedAttachment {
        guard !lifetime.cancelled, !Task.isCancelled else { throw TransferError.cancelled }
        guard data.count <= Archive.expandedLimit else { throw TransferError.tooLarge }
        let url = staging.appendingPathComponent(UUID().uuidString)
        let fd = try openTrackedFile(url)
        var openDescriptor = true
        defer { if openDescriptor { close(fd) } }
        do {
            try data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < bytes.count {
                    guard !lifetime.cancelled, !Task.isCancelled else { throw TransferError.cancelled }
                    let length = min(128 * 1024, bytes.count - offset)
                    let amount = Darwin.write(fd, base.advanced(by: offset), length)
                    if amount < 0 && errno == EINTR { continue }
                    guard amount > 0 else { throw Archive.error(errno) }
                    offset += amount
                }
            }
            openDescriptor = false
            guard close(fd) == 0 else { throw Archive.error(errno) }
            try record(url)
            return StagedAttachment(url: url, name: Archive.sanitize(name), isZip: zipType
                || name.lowercased().hasSuffix(".zip") || Archive.genericZip(url, name: name))
        } catch {
            if lifetime.cancelled { _ = rmdir(staging.path) }
            throw error
        }
    }
}

enum Archive {
    /// CRC verification is bounded and streaming. Never expand into a directory.
    static let expandedLimit: UInt64 = 8 * 1024 * 1024 * 1024
    static func error(_ code: Int32) -> TransferError {
        switch code {
        case ENOSPC, EDQUOT: .insufficientSpace
        case EFBIG: .tooLarge
        case ECANCELED: .cancelled
        default: .writeFailed
        }
    }

    static func readDescriptor(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw TransferError.unreadable }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw TransferError.unreadable
        }
        return fd
    }
    static func newFile(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw error(errno) }
        return fd
    }
    static func size(_ fd: Int32) throws -> Int64 {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw TransferError.unreadable }
        return info.st_size
    }

    static func sanitize(_ name: String) -> String {
        let bad = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
            .union(.illegalCharacters)
        let clean = name.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !clean.isEmpty else { return "附件" }
        guard clean.utf8.count > 180 else { return clean }
        let suffix = String((clean as NSString).pathExtension.prefix(12))
        var base = (clean as NSString).deletingPathExtension
        base = String(base.prefix(145))
        while base.utf8.count > 126 { base.removeLast() }
        if base.isEmpty { base = "附件" }
        if suffix.isEmpty || suffix.utf8.count > 48 { return base }
        return "\(base).\(suffix)"
    }

    static func unique(_ input: String, taken: inout Set<String>) -> String {
        var item = input
        var index = 2
        while !taken.insert(item.precomposedStringWithCanonicalMapping.lowercased()).inserted {
            let name = input as NSString
            let ext = name.pathExtension
            item = "\(name.deletingPathExtension) (\(index))" + (ext.isEmpty ? "" : ".\(ext)")
            index += 1
        }
        return item
    }

    static func genericZip(_ url: URL, name: String) -> Bool {
        // Some providers offer only public.data. Do not mistake an Office file for a ZIP.
        guard ["", "bin", "data", "dat"].contains((name as NSString).pathExtension.lowercased()),
              let fd = try? readDescriptor(url) else { return false }
        defer { close(fd) }
        var prefix = [UInt8](repeating: 0, count: 4)
        return Darwin.read(fd, &prefix, 4) == 4 && prefix == [80, 75, 3, 4]
    }

    @discardableResult
    static func validate(_ url: URL, maxExpanded: UInt64 = expandedLimit) throws -> UInt64 {
        let fd = try readDescriptor(url)
        defer { close(fd) }
        var consumed: UInt64 = 0
        let outcome = BSCheckZip(fd, maxExpanded, &consumed) { Task.isCancelled }
        if outcome == ECANCELED { throw TransferError.cancelled }
        guard outcome == 0 else { throw outcome == EFBIG ? TransferError.tooLarge : .invalidArchive }
        guard consumed <= maxExpanded else { throw TransferError.tooLarge }
        return consumed
    }

    static func write(_ items: [StagedAttachment], to url: URL, ticket: TransferTicket) throws {
        let output = try ticket.openTrackedFile(url, output: true)
        defer { close(output) }
        guard let writer = BSOpenZip(output) else { throw TransferError.writeFailed }
        var taken = Set<String>()
        do {
            var remaining = expandedLimit
            for file in items {
                guard !Task.isCancelled else { throw TransferError.cancelled }
                let input = try readDescriptor(file.url)
                defer { close(input) }
                let bytes = try size(input)
                guard bytes >= 0 && UInt64(bytes) <= remaining else { throw TransferError.tooLarge }
                remaining -= UInt64(bytes)
                let outcome = BSAppendFile(writer, input, unique(file.name, taken: &taken)) { Task.isCancelled }
                guard outcome == 0 else { throw error(outcome) }
            }
        } catch {
            _ = BSFinishZip(writer)
            throw error
        }
        let finished = BSFinishZip(writer)
        guard finished == 0 else { throw error(finished) }
    }
}
