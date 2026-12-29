import AppKit
import BarSpaceCore
import Sparkle
import ServiceManagement
import Testing

@MainActor struct UpdateTests {
    private let feed = URL(string: "https://github.com/ssdiwu/BarSpace/releases/latest/download/appcast.xml")!
    private let local = URL(string: "http://127.0.0.1:9999/appcast.xml")!
    private let key = Data(repeating: 7, count: 32).base64EncodedString()

    @Test func localizedVersionsKeepDailyUpdatesDistinct() {
        let stable = expectedLabel("0.1.5 · 稳定版", "0.1.5 · Stable")
        let daily = expectedLabel("0.1.5 · 每日版 2", "0.1.5 · Daily 2")
        #expect(TrackVersionDisplay.localized("0.1.5 (1)") == stable)
        #expect(TrackVersionDisplay.localized("0.1.5 (2) Daily") == daily)
        #expect(TrackVersionDisplay.localized("0.1.5 (3) Daily") != daily)
        #expect(TrackVersionDisplay.localized("0.1.4") == "0.1.4")
        #expect(TrackVersionDisplay.localized("0.1.5 (1) Daily") == "0.1.5 (1) Daily")
    }

    @Test func authorLinksOpenDirectPublicProfiles() {
        #expect(AboutSettings.github.absoluteString == "https://github.com/ssdiwu")
        #expect(AboutSettings.x.absoluteString == "https://x.com/ssdiwu")
        #expect(AboutSettings.rednote.absoluteString ==
                "https://www.xiaohongshu.com/user/profile/5f82b0c7000000000101fd4b")
    }

    @Test func dailySelectionPreservesStableFeedAndLocalRehearsals() {
        #expect(SoftwareUpdates.feedAddress(validated: feed.absoluteString, track: .stable) == feed.absoluteString)
        #expect(SoftwareUpdates.feedAddress(validated: feed.absoluteString, track: .daily) ==
                "https://raw.githubusercontent.com/ssdiwu/BarSpace/daily/updates/appcast.xml")
        for track in UpdateTrack.allCases {
            #expect(SoftwareUpdates.feedAddress(validated: local.absoluteString, track: track) == local.absoluteString)
            #expect(SoftwareUpdates.feedAddress(validated: nil, track: track) == nil)
        }
    }

    @Test func channelAndIdentityCannotCross() {
        let id = "app.barspace.mac"
        let testID = "app.barspace.rehearsal.test"
        #expect(SoftwareUpdates.accepts(channel: "github", identifier: id, feed: feed, key: key))
        #expect(!SoftwareUpdates.accepts(channel: "github", identifier: id, feed: local, key: key))
        #expect(!SoftwareUpdates.accepts(channel: "github", identifier: testID, feed: feed, key: key))
        #expect(!SoftwareUpdates.accepts(channel: "github", identifier: id, feed: feed, key: ""))
        #expect(!SoftwareUpdates.accepts(channel: "", identifier: id, feed: feed, key: key))
        #expect(!SoftwareUpdates.accepts(channel: "rehearsal", identifier: id, feed: local, key: key))
        #expect(SoftwareUpdates.accepts(channel: "rehearsal", identifier: testID, feed: local, key: key))
        #expect(!SoftwareUpdates.accepts(channel: "rehearsal", identifier: testID, feed: feed, key: key))
    }

    @Test func releaseOrderingAndChannelsAreIndependentOfDisplayNumbers() {
        #expect(UpdateTrack.stable.validIteration("1"))
        #expect(!UpdateTrack.stable.validIteration("2"))
        #expect(UpdateTrack.daily.validIteration("2"))
        #expect(!UpdateTrack.daily.validIteration("1"))
        #expect(!UpdateTrack.stable.accepts(rawChannel: "daily!", channel: nil, version: "9", current: 8))
        #expect(!UpdateTrack.stable.accepts(rawChannel: "", channel: nil, version: "9", current: 8))
        #expect(UpdateTrack.daily.accepts(rawChannel: "daily", channel: "daily", version: "9", current: 8))
        #expect(UpdateTrack.stable.accepts(rawChannel: nil, channel: nil, version: "9", current: 8))
        #expect(UpdateTrack.stable.channels.isEmpty)
        #expect(UpdateTrack.daily.channels == ["daily"])
        #expect(!UpdateTrack.stable.accepts(channel: "daily", version: "7", current: 6))
        #expect(UpdateTrack.daily.accepts(channel: "daily", version: "7", current: 6))
        for track in UpdateTrack.allCases {
            #expect(track.accepts(channel: nil, version: "9", current: 7))
            #expect(!track.accepts(channel: "other", version: "9", current: 7))
            for build in ["6", "7", "07", "009", "8.0", "-1", "９", "8a", "Daily", ""] {
                #expect(!track.accepts(channel: nil, version: build, current: 7))
            }
        }
    }

    @Test func switchingBackPersistsWithoutDowngradingOrInstalling() throws {
        let suite = "app.barspace.test." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let original = SoftwareUpdates()
        original.configureForVerification(store)
        #expect(original.selected == .stable)
        original.select(.daily)
        #expect(original.installed == .stable && original.selected == .daily)
        let daily = SoftwareUpdates()
        daily.configureForVerification(store, installed: .daily)
        #expect(daily.selected == .daily)
        daily.select(.stable)
        #expect(daily.installed == .daily && daily.selected == .stable)
        #expect(daily.trackNote == L10n.text("Settings.update.waitStable"))
        let host = AppModel()
        defer { host.stop() }
        daily.stageForVerification(host)
        daily.select(.daily)
        #expect(daily.selected == .stable && daily.trackFailure != nil)
        let next = SoftwareUpdates()
        next.configureForVerification(store)
        #expect(next.selected == .stable && next.installed == .stable)
    }

    @Test func incompatiblePreferencesPreventAStagedInstall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = PreferencesRepository(directory: dir)
        try repo.save(Preferences())
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(sharing: SharingService(testing: true), verificationStorage: repo)
        defer { model.stop() }
        model.updates.stageForVerification(model)
        let future = Data(#"{"version":10,"preferences":{"gap":5}}"#.utf8)
        try future.write(to: repo.url, options: .atomic)
        #expect(!model.updates.allowTermination() && !model.updates.preparing)
        #expect(try Data(contentsOf: repo.url) == future)
    }

    @Test func pauseOnlyAnEnabledAuthorizedAgent() {
        #expect(AppModel.handoff(status: .notFound, consent: false) == .untouched)
        #expect(AppModel.handoff(status: .notFound, consent: true) == .blocked)
        #expect(AppModel.handoff(status: .notRegistered, consent: false) == .untouched)
        #expect(AppModel.handoff(status: .requiresApproval, consent: true) == .untouched)
        #expect(AppModel.handoff(status: .enabled, consent: false) == .blocked)
        #expect(AppModel.handoff(status: .enabled, consent: true) == .pause)
    }

    @Test func finalCheckUsesLiveActivity() throws {
        let driver = TestAwakePower()
        let awake = AwakeController(power: driver, lid: { .unknown })
        let model = AppModel(verificationAwake: awake)
        defer { model.stop() }
        #expect(!model.updates.enabled)
        #expect(model.updates.allowTermination())
        #expect(model.updateBlocker(unavailable: false) == nil)
        #expect(model.updateBlocker(unavailable: true) != nil)
        awake.start(.system, minutes: 15)
        #expect(awake.running)
        #expect(model.updateBlocker(unavailable: false) == L10n.text("Settings.update.awake"))
        #expect(awake.stop())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.setString("shelf fixture", forType: .string))
        try #require(model.shelf.capture(from: board))
        #expect(model.updateBlocker(unavailable: false) == L10n.text("Settings.update.shelf"))
        #expect(model.shelf.items.count == 1)
        model.shelf.clear()
        #expect(model.updateBlocker(unavailable: false) == nil)
    }

    @Test func aDeferredInstallerMustGuardEveryQuit() throws {
        let model = AppModel()
        let updates = model.updates
        defer { model.stop() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.setString("keep this", forType: .string))
        try #require(model.shelf.capture(from: board))
        #expect(updates.allowTermination()) // ordinary quit before an installation
        updates.stageForVerification(model)
        #expect(!updates.allowTermination())
        updates.handleAbort(NSError(domain: SUSparkleErrorDomain,
                                    code: Int(SUError.installationError.rawValue)))
        #expect(!updates.allowTermination()) // a lost connection need not cancel the installer
        model.shelf.clear()
        #expect(updates.allowTermination())
        #expect(updates.preparing)
        try #require(model.shelf.capture(from: board))
        #expect(!updates.allowTermination()) // after the user clicked Install
        #expect(!updates.preparing)
        #expect(!updates.allowTermination())
        #expect(model.shelf.items.count == 1)
        updates.handleAbort(NSError(domain: SUSparkleErrorDomain,
                                    code: Int(SUError.signatureError.rawValue)))
        #expect(updates.allowTermination()) // definite rejection leaves normal quit alone
        #expect(!updates.preparing)
        model.shelf.clear()
        #expect(updates.allowTermination())
    }

    @Test func optionalDelegateHooksAreExposedToSparkle() {
        let service = SoftwareUpdates()
        for selector in ["standardUserDriverRequestsVersionDisplayer", "allowedChannelsForUpdater:", "updater:shouldProceedWithUpdate:updateCheck:error:",
                         "feedURLStringForUpdater:", "allowedSystemProfileKeysForUpdater:",
                         "updater:willExtractUpdate:", "updater:userDidMakeChoice:forUpdate:state:",
                         "updaterShouldRelaunchApplication:", "updater:didAbortWithError:",
                         "updater:didFinishUpdateCycleForUpdateCheck:error:",
                         "standardUserDriverShouldHandleShowingScheduledUpdate:andInImmediateFocus:",
                         "standardUserDriverWillHandleShowingUpdate:forUpdate:state:",
                         "standardUserDriverDidReceiveUserAttentionForUpdate:",
                         "standardUserDriverWillFinishUpdateSession"] {
            #expect(service.responds(to: NSSelectorFromString(selector)), "Missing callback: \(selector)")
        }
    }
}
