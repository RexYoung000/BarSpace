import AppKit
import BarSpaceCore
import BarSpaceTransfer
import Observation

@MainActor @Observable final class SharingService {
    enum Availability: Equatable {
        case unknown, available, enabled, disabled, missing, unconfirmed
        var title: String {
            switch self {
            case .unknown: L10n.text("Transfer.availability.unknown")
            case .available: L10n.text("Transfer.availability.available")
            case .enabled: L10n.text("Transfer.availability.enabled")
            case .disabled: L10n.text("Transfer.availability.disabled")
            case .missing: L10n.text("Transfer.availability.missing")
            case .unconfirmed: L10n.text("Transfer.availability.unconfirmed")
            }
        }
    }

    private(set) var availability = Availability.unknown
    private(set) var issue: String?
    private(set) var summary: TransferSummary?
    private(set) var connected = false
    @ObservationIgnored private var store: TransferStore?
    @ObservationIgnored private var stream: DispatchSourceFileSystemObject?
    @ObservationIgnored private var nextMaintenance: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var lastEvent: UUID?
    @ObservationIgnored private var lastCheck: Date?
    @ObservationIgnored private var inspection: Task<Void, Never>?
    @ObservationIgnored private let testing: Bool
    @ObservationIgnored private let loadStore: () throws -> TransferStore
    @ObservationIgnored private let boardProvider: @MainActor @Sendable () -> NSPasteboard
    @ObservationIgnored var onNotice: ((IslandNotice) -> Void)?

    init(testing: Bool) {
        self.testing = testing
        boardProvider = { .general }
        loadStore = {
            guard let group = Bundle.main.object(forInfoDictionaryKey: "BarSpaceGroup") as? String, !group.isEmpty else {
                throw TransferError.noGroup
            }
            return try TransferStore.appGroup(group)
        }
    }

    #if BARSPACE_NATIVE_TESTS
    /// Exercise the real watcher and settings against a disposable store and a named board.
    init(verificationStore: TransferStore, board: NSPasteboard) {
        precondition(board.name != .general)
        testing = false
        boardProvider = { board }
        loadStore = { verificationStore }
    }
    #endif

    func open(preferences: inout Preferences) {
        do {
            let directory = try loadStore()
            let options = try directory.options()
            // The extension must work with the app closed. Its shared opt-out is authoritative.
            if !testing {
                preferences.setEnabled(.wechat, options.enabled)
                preferences.retention = Retention(rawValue: options.retentionHours) ?? .day
            }
            store = directory
            connected = true
            lastEvent = directory.lastEvent()?.id
            issue = nil
            if !testing {
                if preferences.action(.wechat, at: .sharing) == .receiveShare { watch(directory) }
                maintain()
            }
        } catch {
            issue = (error as? TransferError)?.localizedDescription ?? L10n.text("Transfer.error.readStorage")
        }
    }

    func reserveUpdate() throws -> TransferLease? {
        if let store { return try store.reserveUpdate() }
        guard let group = Bundle.main.object(forInfoDictionaryKey: "BarSpaceGroup") as? String,
              !group.isEmpty else { return nil }
        return try loadStore().reserveUpdate()
    }

    func configure(_ prefs: Preferences) throws {
        guard !testing else { return }
        guard let store else { throw TransferError.unavailable }
        let enabled = prefs.action(.wechat, at: .sharing) == .receiveShare
        try store.configure(.init(enabled: enabled, retentionHours: prefs.retention.rawValue))
        if !enabled {
            stopWatching()
        } else if stream == nil {
            lastEvent = store.lastEvent()?.id
            watch(store)
        }
        issue = nil
        maintain()
    }

    func inspectExtension(force: Bool = false) {
        if !force, let lastCheck, Date().timeIntervalSince(lastCheck) < 4 { return }
        lastCheck = Date()
        inspection?.cancel()
        // A listing alone can include disabled services. Also check the actual sharing service list
        // for a prospective ZIP file URL, without invoking any service or opening user files.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("BarSpace-Activation.zip")
        let picker = NSSharingServicePicker(items: [path as NSURL])
        let menuTitle = L10n.text("Transfer.share.menuTitle")
        let listed = picker.standardShareMenuItem.submenu?.items.contains { $0.title == menuTitle } == true
        if listed { availability = .available; return }
        inspection = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Self.inspectRegistration() }.value
            if !Task.isCancelled { self?.availability = result }
        }
    }

    nonisolated private static func inspectRegistration() -> Availability {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = ["-m", "-i", "app.barspace.mac.share"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return .unconfirmed }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .missing }
            if text.hasPrefix("-") { return .disabled }
            if text.hasPrefix("+") { return .enabled }
            return .unconfirmed
        } catch { return .unconfirmed }
    }

    private func watch(_ store: TransferStore) {
        let descriptor = Darwin.open(store.eventsURL.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete], queue: .main)
        source.setCancelHandler { Darwin.close(descriptor) }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.receivedEvent() }
        }
        stream = source
        source.resume()
    }

    private func receivedEvent() {
        guard stream != nil else { return }
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, let event = store?.lastEvent(), event.id != lastEvent else { return }
            lastEvent = event.id
            if abs(event.date.timeIntervalSinceNow) <= 10 {
                onNotice?(event.succeeded ? .copied : .copyFailed)
            }
            maintain()
        }
    }

    func maintain() {
        guard let store, !testing else { return }
        let provider = boardProvider
        nextMaintenance?.cancel()
        nextMaintenance = Task { [weak self] in
            var retry = false
            do {
                let hasFiles = try await Task.detached(priority: .utility) { try store.hasPublishedItems() }.value
                guard !Task.isCancelled else { return }
                // No active ZIP, no access to the general pasteboard. If a publication
                // races us, preserve it until the entry's own notification is handled.
                let board = hasFiles ? provider() : nil
                let change = board?.changeCount ?? Int.min
                let filePossible = board?.types?.contains(.fileURL) != false || board?.changeCount != change
                let data = try await Task.detached(priority: .utility) {
                    try store.maintain(currentChange: change, mayContainFile: filePossible) {
                        // Recheck the version immediately before unlinking any expired ZIP.
                        // The file lock is non-blocking on all main-actor operations.
                        if Thread.isMainThread {
                            return MainActor.assumeIsolated { provider().changeCount }
                        }
                        return DispatchQueue.main.sync { provider().changeCount }
                    }
                }.value
                guard !Task.isCancelled else { return }
                self?.summary = data
                self?.issue = nil
            } catch TransferError.storageBusy, TransferError.superseded {
                retry = true
            } catch {
                self?.issue = L10n.text("Transfer.error.maintenance")
                retry = true
            }
            // Schedule the next actual expiration. A protected expired file is checked
            // again on a new share, opening settings, waking up, or relaunching.
            let until = self?.summary?.nextExpiry?.timeIntervalSinceNow
            guard !Task.isCancelled, retry || until != nil else { return }
            try? await Task.sleep(for: .seconds(retry ? 10 : max(1, min(604800, until ?? 60))))
            if !Task.isCancelled { self?.maintain() }
        }
    }

    private func stopWatching() {
        eventTask?.cancel()
        stream?.cancel()
        stream = nil
    }
    func close() {
        stopWatching()
        inspection?.cancel()
        nextMaintenance?.cancel()
    }
}
