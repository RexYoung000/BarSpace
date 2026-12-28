import AppKit
import BarSpaceCore
import ImageIO
import Observation
import Darwin

struct ShelfItem: Identifiable {
    enum Kind { case file, text, image }

    let id = UUID()
    let title: String
    fileprivate let content: Content
    fileprivate weak var store: ShelfStore?

    var kind: Kind {
        switch content {
        case .file: .file
        case .text: .text
        case .image: .image
        }
    }

    var fileURL: URL? {
        if case let .file(reference) = content { return reference.url }
        return nil
    }

    fileprivate struct FileReference: Equatable {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let created: Int
        let nanos: Int
    }

    fileprivate enum Content: Equatable {
        case file(FileReference)
        case text(Data)
        case image(Data, NSPasteboard.PasteboardType)

        var byteCount: Int {
            switch self {
            case .file: 0
            case let .text(data), let .image(data, _): data.count
            }
        }
    }

    @MainActor func dragWriter() -> (any NSPasteboardWriting)? {
        store?.writer(for: id)
    }
}

@MainActor @Observable final class ShelfStore {
    private(set) var items: [ShelfItem] = []
    var countLabel: String {
        items.count == 1 ? L10n.text("Shelf.oneItem") : L10n.format("Shelf.count", items.count)
    }
    private(set) var message: String?

    private static let capacity = 20
    private static let mebibyte = 1_024 * 1_024
    private static let textLimit = mebibyte
    private static let byteLimit = 16 * mebibyte

    init() {}

    @discardableResult
    func capture(from board: NSPasteboard, filesOnly: Bool = false) -> Bool {
        let generation = board.changeCount
        guard let types = board.types, !types.isEmpty else { return fail(.unsupported) }
        guard !Self.isProtected(types) else { return fail(.protected) }
        guard let sources = board.pasteboardItems, !sources.isEmpty else { return fail(.unsupported) }
        // Check the entire batch before requesting even the first representation.
        guard !sources.contains(where: { Self.isProtected($0.types) }) else { return fail(.protected) }
        if filesOnly && !sources.allSatisfy({ $0.types.contains(.fileURL) }) { return fail(.filesOnly) }
        do throws(Issue) {
            let next = try inserting(sources, read: readItem)
            guard board.changeCount == generation else { return fail(.changed) }
            items = next
            message = nil
            return true
        } catch {
            return fail(error)
        }
    }

    @discardableResult
    func acceptFiles(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return fail(.unsupported) }
        do throws(Issue) {
            items = try inserting(urls, read: fileItem)
            message = nil
            return true
        } catch {
            return fail(error)
        }
    }

    @discardableResult
    func copy(_ id: UUID, to board: NSPasteboard) -> Bool {
        let generation = board.changeCount
        guard let writer = writer(for: id) as? NSPasteboardItem else { return false }
        // Materialize the one requested representation before touching the destination.
        guard writer.types.count == 1, let type = writer.types.first,
              let bytes = writer.data(forType: type), !bytes.isEmpty else { return fail(.write) }
        guard board.changeCount == generation else { return fail(.changed) }
        // AppKit cannot roll back a failed write. Never read the destination for a backup.
        let prepared = board.prepareForNewContents(with: [.currentHostOnly])
        guard board.changeCount == prepared else { return fail(.changed) }
        guard board.writeObjects([writer]) else {
            // A competing writer owns the new generation. Never erase it to retry.
            guard board.changeCount == prepared else { return fail(.changed) }
            guard board.setData(bytes, forType: type) else { return fail(.write) }
            message = nil
            return true
        }
        message = nil
        return true
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        message = nil
    }

    func clear() {
        items.removeAll()
        message = nil
    }

    func dismissMessage() {
        message = nil
    }

    fileprivate func writer(for id: UUID) -> (any NSPasteboardWriting)? {
        guard let item = items.first(where: { $0.id == id }) else {
            fail(.missing)
            return nil
        }
        let writer = NSPasteboardItem()
        let ready: Bool
        switch item.content {
        case let .file(reference):
            guard Self.localFile(reference.url) == reference else {
                fail(.file)
                return nil
            }
            ready = writer.setString(reference.url.absoluteString, forType: .fileURL)
        case let .text(data):
            ready = writer.setData(data, forType: .string)
        case let .image(data, type):
            ready = writer.setData(data, forType: type)
        }
        guard ready else {
            fail(.write)
            return nil
        }
        return writer
    }

    private enum Issue: Error {
        case protected, unsupported, filesOnly, file, missing, full, textSize, totalSize, imageData, changed, write

        @MainActor var message: String {
            switch self {
            case .protected: L10n.text("Shelf.store.protected")
            case .unsupported: L10n.text("Shelf.store.unsupported")
            case .filesOnly: L10n.text("Shelf.filesOnly")
            case .file: L10n.text("Shelf.store.file")
            case .missing: L10n.text("Shelf.store.missing")
            case .full: L10n.format("Shelf.store.full", ShelfStore.capacity)
            case .textSize: L10n.format("Shelf.store.textSize", ShelfStore.textLimit / ShelfStore.mebibyte)
            case .totalSize: L10n.format("Shelf.store.totalSize", ShelfStore.byteLimit / ShelfStore.mebibyte)
            case .imageData: L10n.text("Shelf.store.imageData")
            case .changed: L10n.text("Shelf.store.changed")
            case .write: L10n.text("Shelf.store.write")
            }
        }
    }

    @discardableResult
    private func fail(_ issue: Issue) -> Bool {
        message = issue.message
        return false
    }

    // Stage a complete replacement. The first occurrence in the incoming batch stays first.
    private func inserting<T>(_ sources: [T], read: (T) throws(Issue) -> ShelfItem) throws(Issue) -> [ShelfItem] {
        var next = items
        var bytes = items.reduce(0) { $0 + $1.content.byteCount }
        for source in sources.reversed() {
            let item = try read(source)
            if let index = next.firstIndex(where: { $0.content == item.content }) {
                let existing = next.remove(at: index)
                next.insert(existing, at: 0)
            } else {
                guard next.count < Self.capacity else { throw .full }
                bytes += item.content.byteCount
                guard bytes <= Self.byteLimit else { throw .totalSize }
                next.insert(item, at: 0)
            }
        }
        return next
    }

    private static func isProtected(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        types.contains {
            let name = $0.rawValue.lowercased()
            return name.contains("confidential") || name.contains("concealed") || name.contains("transient")
                || name == "com.agilebits.onepassword"
        }
    }

    private static func localFile(_ url: URL) -> ShelfItem.FileReference? {
        guard url.isFileURL, ["", "localhost"].contains(url.host(percentEncoded: true)?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !url.path.hasPrefix("//"), !url.path.utf8.contains(0) else { return nil }
        // Rebuild the URL to avoid trusting cached resource values on a later copy or drag.
        let file = URL(fileURLWithPath: url.path, isDirectory: url.hasDirectoryPath).standardizedFileURL
        guard let values = try? file.resourceValues(forKeys: [.volumeIsLocalKey, .isReadableKey, .isDirectoryKey, .isRegularFileKey]),
              values.volumeIsLocal == true, values.isReadable == true,
              values.isRegularFile == true || values.isDirectory == true else { return nil }
        var s = stat()
        guard file.path.withCString({ lstat($0, &s) }) == 0,
              [S_IFDIR, S_IFREG].contains(s.st_mode & S_IFMT) else { return nil }
        let location = URL(fileURLWithPath: file.path, isDirectory: values.isDirectory == true)
        return .init(url: location, device: s.st_dev, inode: s.st_ino,
                     created: s.st_birthtimespec.tv_sec, nanos: s.st_birthtimespec.tv_nsec)
    }

    private func fileItem(_ url: URL) throws(Issue) -> ShelfItem {
        guard let file = Self.localFile(url) else { throw .file }
        return ShelfItem(title: file.url.lastPathComponent, content: .file(file), store: self)
    }

    private func readItem(_ item: NSPasteboardItem) throws(Issue) -> ShelfItem {
        if item.types.contains(.fileURL) {
            guard let value = item.string(forType: .fileURL), let url = URL(string: value) else { throw .file }
            return try fileItem(url)
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init("public.jpeg")]
        if let type = imageTypes.first(where: { item.types.contains($0) }) {
            guard let data = item.data(forType: type) else { throw .imageData }
            guard data.count <= Self.byteLimit else { throw .totalSize }
            // Keep the original encoded representation. Never expand pixels for the shelf.
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == type.rawValue,
                  CGImageSourceGetStatus(source) == .statusComplete,
                  let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = metadata[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = metadata[kCGImagePropertyPixelHeight] as? Int, height > 0 else { throw .imageData }
            let title = L10n.format("Shelf.store.image", width, height)
            return ShelfItem(title: title, content: .image(data, type), store: self)
        }
        guard item.types.contains(.string), let data = item.data(forType: .string), !data.isEmpty else {
            throw .unsupported
        }
        guard data.count <= Self.textLimit else { throw .textSize }
        guard let text = String(data: data, encoding: .utf8) else { throw .unsupported }
        let preview = String(text.unicodeScalars.prefix(256))
        let line = preview.prefix(80).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let title = line.trimmingCharacters(in: .whitespaces)
        return ShelfItem(title: title.isEmpty ? L10n.text("Shelf.store.text") : title, content: .text(data), store: self)
    }
}
