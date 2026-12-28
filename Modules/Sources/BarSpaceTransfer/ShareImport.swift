import AppKit
import UniformTypeIdentifiers

/// A provider may finish after its host has cancelled. Resume the waiting task only
/// once, and never allow such a completion to advance to publication.
private final class PendingAttachment: @unchecked Sendable {
    typealias Reply = @Sendable (Result<StagedAttachment, Error>) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<StagedAttachment, Error>?
    private var work: Progress?
    private var done = false

    func open(_ value: CheckedContinuation<StagedAttachment, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        continuation = value
        return true
    }
    func track(_ value: Progress?) {
        lock.lock()
        if done { lock.unlock(); return }
        work = value
        lock.unlock()
    }
    func finish(_ result: Result<StagedAttachment, Error>, cancelling: Bool = false) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        let c = continuation, activity = work
        continuation = nil
        work = nil
        lock.unlock()
        if cancelling { activity?.cancel() }
        c?.resume(with: result)
    }

    @MainActor static func receive(
        _ request: (@escaping Reply) -> Progress?
    ) async throws -> StagedAttachment {
        let item = PendingAttachment()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                guard item.open(c) else { c.resume(throwing: TransferError.cancelled); return }
                item.track(request { result in item.finish(result) })
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120) { [weak item] in
                    item?.finish(.failure(TransferError.unreadable), cancelling: true)
                }
            }
        } onCancel: {
            item.finish(.failure(TransferError.cancelled), cancelling: true)
        }
    }
}

@MainActor public enum ShareImport {
    /// One provider represents one attachment even if it offers several types.
    /// Keep the order in which the sharing application supplied the attachments.
    public static func collect(_ items: [NSExtensionItem], for ticket: TransferTicket) async throws -> [StagedAttachment] {
        var result: [StagedAttachment] = []
        for item in items {
            let providers = item.attachments ?? []
            var group: [StagedAttachment] = []
            for provider in providers {
                guard !Task.isCancelled else { throw TransferError.cancelled }
                group.append(try await load(provider, ticket: ticket, number: result.count + group.count + 1))
            }
            if let message = item.attributedContentText?.string, !message.isEmpty {
                let bytes = Data(message.utf8)
                // Some senders expose the same plain text twice. Collapse only an exact
                // duplicate. Never treat user-provided body text as the optional title.
                let duplicated = zip(providers, group).contains { provider, part in
                    guard provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          !part.isZip, let size = try? StoredIdentity.file(part.url).size,
                          size == bytes.count else { return false }
                    return (try? Data(contentsOf: part.url, options: .mappedIfSafe)) == bytes
                }
                if !duplicated { group.insert(try ticket.stage(data: bytes, name: "聊天记录.txt"), at: 0) }
            }
            guard !group.isEmpty else { throw TransferError.noItems }
            result.append(contentsOf: group)
        }
        guard !result.isEmpty else { throw TransferError.noItems }
        return result
    }

    private static func load(_ provider: NSItemProvider, ticket: TransferTicket, number: Int) async throws -> StagedAttachment {
        let offered = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = suggested?.isEmpty == false ? suggested : nil

        let nativeZip = offered.first { $0.conforms(to: .zip) }
        // The provider's representations are ordered by fidelity. In particular,
        // generic bytes can carry the original, followed by an image preview.
        let preferred = nativeZip ?? offered.first {
            $0 == .url || ($0.conforms(to: .data) && !$0.conforms(to: .url))
        }
        // A provider's file URL and its ZIP representation can name the same
        // item. Try the readable local file first, then the ZIP representation
        // only. An inaccessible original must not silently become its thumbnail.
        let explicitFile = offered.first { $0.conforms(to: .fileURL) }
        if let link = explicitFile ?? (preferred == .url ? .url : nil) {
            do {
                return try await stageReference(link, provider: provider, name: name, number: number,
                                                ticket: ticket, isZip: nativeZip != nil)
            } catch TransferError.unreadable where nativeZip != nil {
                guard !Task.isCancelled else { throw TransferError.cancelled }
            }
        }
        guard let type = preferred, type != .url else { throw TransferError.unsupported }

        let zip = type.conforms(to: .zip)
        let fallback = type.conforms(to: .plainText) ? "聊天记录" : "附件 \(number)"
        let ext = type.preferredFilenameExtension ?? (type.conforms(to: .plainText) ? "txt" : "")
        var qualified = name ?? fallback
        if (qualified as NSString).pathExtension.isEmpty && !ext.isEmpty { qualified += "." + ext }
        let outputName = qualified

        // File representation lets a provider send a large ZIP without loading its contents into memory.
        // Its temporary URL is valid only during this callback. Stage the bytes before returning.
        do {
            return try await PendingAttachment.receive { reply in
                provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { temporary, error in
                    guard let temporary, error == nil else { reply(.failure(TransferError.unsupported)); return }
                    reply(Result {
                        try ticket.stage(file: temporary, suggestedName: outputName, zipType: zip)
                    })
                }
            }
        } catch TransferError.unsupported {
            guard !Task.isCancelled else { throw TransferError.cancelled }
            return try await PendingAttachment.receive { reply in
                provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                    reply(Result {
                        guard let data, error == nil else { throw TransferError.unreadable }
                        return try ticket.stage(data: data, name: outputName, zipType: zip)
                    })
                }
            }
        }
    }

    private static func stageReference(_ link: UTType, provider: NSItemProvider,
                                       name: String?, number: Int, ticket: TransferTicket,
                                       isZip: Bool) async throws -> StagedAttachment {
        try await PendingAttachment.receive { reply in
            provider.loadItem(forTypeIdentifier: link.identifier, options: nil) { value, error in
                reply(Result {
                    guard error == nil else { throw TransferError.unreadable }
                    let url: URL?
                    if let reference = value as? URL { url = reference }
                    else if let data = value as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                    else if let string = value as? String { url = URL(string: string) }
                    else { url = nil }
                    guard let url else { throw TransferError.unreadable }
                    if !url.isFileURL {
                        guard link == .url, url.scheme != nil else { throw TransferError.unreadable }
                        return try ticket.stage(data: Data(url.absoluteString.utf8), name: "链接 \(number).txt")
                    }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    var displayName = name ?? url.lastPathComponent
                    if (displayName as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty {
                        displayName += "." + url.pathExtension
                    }
                    return try ticket.stage(file: url, suggestedName: displayName, zipType: isZip)
                })
            }
            return nil
        }
    }

    /// Cleanup and the extension can contend for a very short file lock. Wait
    /// asynchronously only for operations that have not acquired it yet. Never
    /// retry a provider callback or a clipboard write. Keep the initial ticket order.
    private static func whenAvailable<T>(_ board: NSPasteboard, intent: TransferIntent,
                                         perform: () throws -> T) async throws -> T {
        let deadline = ContinuousClock.now + .milliseconds(600)
        var delay = 8
        while true {
            guard !Task.isCancelled else { throw TransferError.cancelled }
            guard board.changeCount == intent.clipboardChange else { throw TransferError.superseded }
            do { return try perform() }
            catch TransferError.storageBusy where ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(delay))
                delay = min(64, delay * 2)
            }
        }
    }

    /// All clipboard access stays on the owning thread. Read only the generation.
    @discardableResult
    public static func copy(_ items: [NSExtensionItem], store: TransferStore, pasteboard: NSPasteboard,
                            intent previous: TransferIntent? = nil) async throws -> URL {
        let lease = try store.reserveCopy()
        defer { withExtendedLifetime(lease) {} }
        let intent = previous ?? TransferIntent(clipboardChange: pasteboard.changeCount)
        let ticket = try await whenAvailable(pasteboard, intent: intent) { try store.begin(intent: intent) }
        do {
            let input = try await collect(items, for: ticket)
            let worker = Task.detached(priority: .userInitiated) { try store.prepare(ticket, files: input) }
            let prepared = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { throw TransferError.cancelled }
            let file = try await whenAvailable(pasteboard, intent: intent) {
                try store.commitOnce(prepared, currentChange: { pasteboard.changeCount }) { url in
                    let generation = pasteboard.prepareForNewContents(with: [.currentHostOnly])
                    guard pasteboard.changeCount == generation, pasteboard.writeObjects([url as NSURL]) else {
                        throw TransferError.clipboard
                    }
                    return pasteboard.changeCount
                }
            }
            store.discard(ticket)
            return file
        } catch {
            if Task.isCancelled { store.discard(ticket); throw TransferError.cancelled }
            store.noteFailure(ticket)
            throw (error as? TransferError) ?? .writeFailed
        }
    }
}
