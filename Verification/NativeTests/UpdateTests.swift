import AppKit
import BarSpaceCore
import Sparkle
import ServiceManagement
import Testing

@MainActor struct UpdateTests {
    private let feed = URL(string: "https://github.com/ssdiwu/BarSpace/releases/latest/download/appcast.xml")!
    private let local = URL(string: "http://127.0.0.1:9999/appcast.xml")!
    private let key = Data(repeating: 7, count: 32).base64EncodedString()

    @Test func authorLinksOpenDirectPublicProfiles() {
        #expect(AboutSettings.github.absoluteString == "https://github.com/ssdiwu")
        #expect(AboutSettings.rednote.absoluteString ==
                "https://www.xiaohongshu.com/user/profile/5f82b0c7000000000101fd4b")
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
        for selector in ["feedURLStringForUpdater:", "allowedSystemProfileKeysForUpdater:",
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
