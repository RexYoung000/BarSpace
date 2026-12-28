import AppKit
import BarSpaceCore
import BarSpaceTransfer
import Observation
import Sparkle

/// One updater for the host. Never create a session for a development copy.
@MainActor @Observable final class SoftwareUpdates: NSObject {
    private(set) var enabled = false
    private(set) var availableVersion: String?
    private(set) var lastCheck: Date?
    private(set) var automatic = false
    private(set) var failure: String?
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var unavailable: () -> Bool = { true }
    @ObservationIgnored private var installLease: TransferLease?
    @ObservationIgnored private var validatedFeed: String?
    @ObservationIgnored private var staged = false
    @ObservationIgnored private(set) var preparing = false

    static func accepts(channel: String, identifier: String, feed: URL, key: String) -> Bool {
        guard Data(base64Encoded: key)?.count == 32 else { return false }
        switch channel {
        case "github":
            return identifier == "app.barspace.mac" &&
                feed.absoluteString == "https://github.com/ssdiwu/BarSpace/releases/latest/download/appcast.xml"
        case "rehearsal":
            return identifier.hasPrefix("app.barspace.rehearsal.") &&
                feed.scheme == "http" && feed.host == "127.0.0.1" && feed.port != nil
        default: return false
        }
    }

    func start(for host: AppModel, unavailable: @escaping () -> Bool) {
        guard !host.testing, controller == nil, let info = Bundle.main.infoDictionary,
              let channel = info["BarSpaceUpdateChannel"] as? String, !channel.isEmpty else { return }
        guard let id = Bundle.main.bundleIdentifier, let key = info["SUPublicEDKey"] as? String,
              let address = info["SUFeedURL"] as? String, let feed = URL(string: address),
              Self.accepts(channel: channel, identifier: id, feed: feed, key: key) else {
            failure = L10n.text("Settings.update.configuration")
            return
        }
        validatedFeed = address
        self.model = host
        self.unavailable = unavailable
        host.resumeBackgroundAfterUpdate()
        let standard = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self,
                                                    userDriverDelegate: self)
        do {
            try standard.updater.start()
            controller = standard
            automatic = standard.updater.automaticallyChecksForUpdates
            lastCheck = standard.updater.lastUpdateCheckDate
            enabled = true
        } catch {
            failure = error.localizedDescription
        }
    }

    func setAutomatic(_ value: Bool) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = value
        automatic = updater.automaticallyChecksForUpdates
    }

    var actionTitle: String {
        if let availableVersion { return L10n.format("Settings.update.available", availableVersion) }
        return L10n.text("Settings.update.check")
    }

    func check() {
        guard let controller, !preparing, !unavailable() else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    /// Sparkle can ask to relaunch well after it originally offered the update.
    /// Re-evaluate live state here and once more if AppKit is asked to quit.
    func allowTermination() -> Bool {
        // After extraction Sparkle also watches ordinary quits. A denied
        // relaunch or a dismissed alert does not cancel a staged installation.
        guard staged else { return true }
        guard preparing else { return prepareInstallation() }
        guard let model else { return false }
        guard let reason = model.updateBlocker(unavailable: unavailable()) else { return true }
        cancelPreparation()
        explain(reason)
        return false
    }

    private func prepareInstallation() -> Bool {
        guard let model else { return false }
        if let reason = model.updateBlocker(unavailable: unavailable()) {
            explain(reason)
            return false
        }
        do {
            installLease = try model.sharing.reserveUpdate()
        } catch {
            explain(L10n.text("Settings.update.share"))
            return false
        }
        preparing = true
        guard model.testing || model.pauseBackgroundForUpdate() else {
            cancelPreparation()
            explain(L10n.text("Settings.update.service"))
            return false
        }
        return true
    }

    private func cancelPreparation() {
        guard preparing else { return }
        preparing = false
        installLease = nil
        model?.resumeBackgroundAfterUpdate()
    }

    #if BARSPACE_NATIVE_TESTS
    func stageForVerification(_ host: AppModel) {
        precondition(host.testing)
        model = host
        unavailable = { false }
        staged = true
    }
    #endif

    private func explain(_ reason: String) {
        guard model?.testing != true else { return }
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = L10n.text("Settings.update.deferred")
            alert.informativeText = reason
            alert.addButton(withTitle: L10n.text("Settings.update.later"))
            alert.runModal()
        }
    }
}

extension SoftwareUpdates: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? { validatedFeed }
    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        staged = true
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if state.stage == .installing {
            staged = choice != .skip
            if !staged { cancelPreparation() }
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        staged = true
        return allowTermination()
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        handleAbort(error as NSError)
    }

    func handleAbort(_ reason: NSError) {
        // A generic installation error can be a disconnected installer still
        // watching for exit. Clear the guard only for definite failures.
        if reason.domain == SUSparkleErrorDomain,
           [SUError.signatureError, .unarchivingError, .validationError, .installationCanceledError,
            .installationAuthorizeLaterError].contains(where: { $0.rawValue == reason.code }) {
            staged = false
        }
        cancelPreparation()
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        lastCheck = updater.lastUpdateCheckDate
        if error != nil { cancelPreparation() }
    }
}

extension SoftwareUpdates: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = handleShowingUpdate ? nil : update.displayVersionString
        DispatchQueue.main.async { [weak self] in
            self?.lastCheck = self?.controller?.updater.lastUpdateCheckDate
            self?.availableVersion = version
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        DispatchQueue.main.async { [weak self] in self?.availableVersion = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        DispatchQueue.main.async { [weak self] in self?.availableVersion = nil }
    }
}
