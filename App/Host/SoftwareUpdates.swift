import AppKit
import BarSpaceCore
import BarSpaceTransfer
import Observation
import Sparkle

/// The distribution environment (GitHub or loopback) is independent of the
/// installed build and the set of releases this user wants to receive.
enum UpdateTrack: String, CaseIterable {
    case stable, daily

    var title: String { L10n.text(self == .stable ? "Settings.update.stable" : "Settings.update.daily") }
    func validIteration(_ value: String) -> Bool {
        guard let number = Int(value), String(number) == value else { return false }
        return self == .stable ? number == 1 : number > 1
    }

    var channels: Set<String> { self == .daily ? ["daily"] : [] }

    func accepts(rawChannel: Any?, channel: String?, version: String, current: Int) -> Bool {
        // Sparkle normalizes an invalid channel to nil. Only a genuinely
        // absent marker is a stable release.
        if let rawChannel {
            guard let raw = rawChannel as? String, !raw.isEmpty, raw == channel else { return false }
        } else if channel != nil { return false }
        return accepts(channel: channel, version: version, current: current)
    }

    func accepts(channel: String?, version: String, current: Int) -> Bool {
        guard channel == nil || channel.map(channels.contains) == true,
              let number = Int(version), String(number) == version else { return false }
        return number > current && current > 0
    }
}

/// One updater for the host. Never create a session for a development copy.
@MainActor @Observable final class SoftwareUpdates: NSObject {
    private static let preference = "BarSpace.UpdateTrack"
    private(set) var selected: UpdateTrack = .stable
    private(set) var installed: UpdateTrack = .stable
    private(set) var trackFailure: String?
    @ObservationIgnored private var currentBuild = 0
    @ObservationIgnored private var defaults: UserDefaults?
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
    @ObservationIgnored private var targetBuild: Int?
    @ObservationIgnored private var relaunch = false
    @ObservationIgnored private var context: UpdateContinuity.Context?
    @ObservationIgnored private var handoff: UpdateContinuity?
    @ObservationIgnored private var armed = false
    @ObservationIgnored private var recovery: UpdateContinuity?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    var recoveringClipboard: Bool { recovery?.pendingClipboard == true }
    @ObservationIgnored private var preparationTimeout: Task<Void, Never>?
    @ObservationIgnored private(set) var preparing = false

    private static let stableFeed = "https://github.com/ssdiwu/BarSpace/releases/latest/download/appcast.xml"
    private static let dailyFeed = "https://raw.githubusercontent.com/ssdiwu/BarSpace/daily/updates/appcast.xml"

    static func feedAddress(validated: String?, track: UpdateTrack) -> String? {
        // The distribution URL is pinned. Never redirect a local rehearsal to production.
        track == .daily && validated == stableFeed ? dailyFeed : validated
    }

    static func accepts(channel: String, identifier: String, feed: URL, key: String) -> Bool {
        guard Data(base64Encoded: key)?.count == 32 else { return false }
        switch channel {
        case "github":
            return identifier == "app.barspace.mac" &&
                feed.absoluteString == stableFeed
        case "rehearsal":
            return identifier.hasPrefix("app.barspace.rehearsal.") &&
                feed.scheme == "http" && feed.host == "127.0.0.1" && feed.port != nil
        default: return false
        }
    }

    func start(for host: AppModel, unavailable: @escaping () -> Bool) {
        guard !host.testing, controller == nil, let info = Bundle.main.infoDictionary,
              let channel = info["BarSpaceUpdateChannel"] as? String, !channel.isEmpty else { return }
        guard let build = info["CFBundleVersion"] as? String, let number = Int(build),
              number > 0, String(number) == build,
              let label = info["BarSpaceBuildTrack"] as? String, let track = UpdateTrack(rawValue: label),
              let iteration = info["BarSpaceBuildIteration"] as? String, track.validIteration(iteration),
              let id = Bundle.main.bundleIdentifier, let key = info["SUPublicEDKey"] as? String,
              let address = info["SUFeedURL"] as? String, let feed = URL(string: address),
              Self.accepts(channel: channel, identifier: id, feed: feed, key: key) else {
            failure = L10n.text("Settings.update.configuration")
            return
        }
        currentBuild = number
        installed = track
        loadSelection(from: .standard)
        validatedFeed = address
        self.model = host
        self.unavailable = unavailable
        let context = UpdateContinuity.Context(application: id, location: Bundle.main.bundleURL.standardizedFileURL.path,
                                               build: number, defaults: .standard)
        self.context = context
        // Claim temporary payloads before the normal orphan cleanup starts.
        do {
            recovery = try UpdateContinuity.receive(host, context: context)
            if recovery != nil { retryRecovery() }
        } catch { host.errorMessage = L10n.text("Settings.update.restoreFailed") }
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

    private func retryRecovery() {
        recoveryTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(attempt < 4 ? 250 : 2_000)) }
                catch { return }
                guard let self, let host = self.model, let recovery = self.recovery else { return }
                do {
                    let pending = recovery.pendingClipboard
                    if try recovery.claimAvailable(host) {
                        self.recovery = nil
                        host.refreshClipboard()
                        return
                    }
                    if pending && !recovery.pendingClipboard { host.refreshClipboard() }
                    attempt += 1
                } catch {
                    self.recovery = nil
                    host.shelf.awaitingUpdateItems = false
                    host.errorMessage = L10n.text("Settings.update.restoreFailed")
                    host.refreshClipboard()
                    return
                }
            }
        }
    }

    private func loadSelection(from store: UserDefaults) {
        defaults = store
        selected = store.string(forKey: Self.preference).flatMap(UpdateTrack.init(rawValue:)) ?? .stable
    }

    func select(_ track: UpdateTrack) {
        guard enabled, let defaults else { return }
        guard !preparing, !staged, controller?.updater.sessionInProgress != true else {
            trackFailure = L10n.text("Settings.update.trackBusy")
            return
        }
        let previous = selected
        defaults.set(track.rawValue, forKey: Self.preference)
        guard defaults.synchronize(), defaults.string(forKey: Self.preference) == track.rawValue else {
            defaults.set(previous.rawValue, forKey: Self.preference)
            trackFailure = L10n.text("UI.settings.saveFailed")
            return
        }
        selected = track
        availableVersion = nil
        trackFailure = nil
        if automatic { controller?.updater.resetUpdateCycleAfterShortDelay() }
    }

    var trackNote: String {
        if let trackFailure { return trackFailure }
        if selected == .daily { return L10n.text("Settings.update.dailyNote") }
        return L10n.text(installed == .daily ? "Settings.update.waitStable" : "Settings.update.stableNote")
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

    // A staged installer can also run on an ordinary quit. Only an explicit
    // Sparkle relaunch may transfer live sessions. A deferred quit keeps the
    // original safety checks, even after a lost connection to the installer.
    private var canTransfer: Bool {
        guard relaunch, let context, let targetBuild else { return false }
        return targetBuild > context.build
    }

    func allowTermination() -> Bool {
        guard staged else { return true }
        guard let model, preparing || prepareInstallation() else { return false }
        if let reason = model.updateBlocker(unavailable: unavailable(), canTransfer: canTransfer) {
            return deferInstallation(reason)
        }
        guard model.backupBeforeUpdate() else { return deferInstallation(L10n.text("Settings.update.backup")) }
        do {
            if let handoff {
                guard canTransfer else { return deferInstallation(L10n.text("Settings.update.transferFailed")) }
                try handoff.arm(model)
            } else if model.awake.needsStop || model.shelf.hasContentAtRiskOnUpdate() {
                return deferInstallation(L10n.text("Settings.update.busy"))
            }
            armed = true
            return true
        } catch { return deferInstallation(L10n.text("Settings.update.transferFailed")) }
    }

    /// Called only from applicationWillTerminate, after AppKit accepted the quit.
    func finishTermination() {
        recoveryTask?.cancel()
        recovery?.cancel()
        recovery = nil
        preparationTimeout?.cancel()
        guard armed, let model else {
            cancelPreparation()
            return
        }
        handoff?.leave(model)
    }

    private func prepareInstallation() -> Bool {
        guard let model else { return false }
        guard recovery == nil else { return deferInstallation(L10n.text("Settings.update.busy")) }
        if let reason = model.updateBlocker(unavailable: unavailable(), canTransfer: canTransfer) {
            return deferInstallation(reason)
        }
        guard model.backupBeforeUpdate() else { return deferInstallation(L10n.text("Settings.update.backup")) }
        do { installLease = try model.sharing.reserveUpdate() }
        catch { return deferInstallation(L10n.text("Settings.update.share")) }
        preparing = true
        model.refreshClipboard()
        if canTransfer, let context, let targetBuild {
            do { handoff = try UpdateContinuity.prepare(model, context: context, target: targetBuild) }
            catch { return deferInstallation(L10n.text("Settings.update.transferFailed")) }
        }
        guard model.testing || model.pauseBackgroundForUpdate() else {
            return deferInstallation(L10n.text("Settings.update.service"))
        }
        preparationTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) }
            catch { return }
            self?.cancelPreparation()
        }
        return true
    }

    private func deferInstallation(_ reason: String) -> Bool {
        cancelPreparation()
        explain(reason)
        return false
    }

    private func cancelPreparation() {
        relaunch = false
        guard preparing else { return }
        preparationTimeout?.cancel()
        preparationTimeout = nil
        handoff?.cancel()
        handoff = nil
        armed = false
        preparing = false
        installLease = nil
        model?.resumeBackgroundAfterUpdate()
        model?.refreshClipboard()
    }

    #if BARSPACE_NATIVE_TESTS
    func configureForVerification(_ store: UserDefaults, installed: UpdateTrack = .stable) {
        precondition(store !== UserDefaults.standard)
        loadSelection(from: store)
        self.installed = installed
        enabled = true
    }

    func stageForVerification(_ host: AppModel, from source: UpdateContinuity.Context? = nil,
                              to destination: Int? = nil) {
        context = source
        targetBuild = destination
        relaunch = source != nil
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
    func allowedChannels(for updater: SPUUpdater) -> Set<String> { selected.channels }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard selected.accepts(rawChannel: item.propertiesDictionary["sparkle:channel"],
                               channel: item.channel, version: item.versionString, current: currentBuild) else {
            throw NSError(domain: "BarSpace.Update", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L10n.text("Settings.update.ineligible")])
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        Self.feedAddress(validated: validatedFeed, track: selected)
    }
    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        targetBuild = Int(item.versionString)
        staged = true
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .install { targetBuild = Int(update.versionString) }
        if state.stage == .installing {
            staged = choice != .skip
            if !staged { cancelPreparation() }
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        staged = true
        relaunch = true
        return preparing || prepareInstallation()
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
        if trackFailure == L10n.text("Settings.update.trackBusy") { trackFailure = nil }
        if error != nil { cancelPreparation() }
    }
}

/// The signed feed keeps its canonical display string. Only translate it
/// for presentation, leaving Sparkle's numeric comparison untouched.
final class TrackVersionDisplay: NSObject, SUVersionDisplay {
    static func localized(_ label: String) -> String {
        guard let parts = label.wholeMatch(of: /([0-9]+\.[0-9]+\.[0-9]+) \(([0-9]+)\)( Daily)?/) else { return label }
        let track: UpdateTrack = parts.3 == nil ? .stable : .daily
        guard track.validIteration(String(parts.2)) else { return label }
        return format(String(parts.1), track: track, iteration: String(parts.2))
    }

    static func format(_ version: String, track: UpdateTrack, iteration: String) -> String {
        version + " · " + track.title + (track == .daily ? " " + iteration : "")
    }

    private func label(_ version: String) -> String {
        let info = Bundle.main.infoDictionary
        guard let iteration = info?["BarSpaceBuildIteration"] as? String,
              let name = info?["BarSpaceBuildTrack"] as? String, let track = UpdateTrack(rawValue: name) else { return version }
        return Self.format(version, track: track, iteration: iteration)
    }

    func formatUpdateVersion(fromUpdate update: SUAppcastItem,
                             andBundleDisplayVersion current: AutoreleasingUnsafeMutablePointer<NSString>,
                             withBundleVersion build: String) -> String {
        current.pointee = label(current.pointee as String) as NSString
        return Self.localized(update.displayVersionString)
    }

    func formatBundleDisplayVersion(_ version: String, withBundleVersion build: String,
                                    matchingUpdate: SUAppcastItem?) -> String {
        label(version)
    }
}

extension SoftwareUpdates: SPUStandardUserDriverDelegate {
    nonisolated func standardUserDriverRequestsVersionDisplayer() -> (any SUVersionDisplay)? {
        TrackVersionDisplay()
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = handleShowingUpdate ? nil : TrackVersionDisplay.localized(update.displayVersionString)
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
