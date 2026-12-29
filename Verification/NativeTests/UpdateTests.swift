import AppKit
import BarSpaceCore
import BarSpaceSystem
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

@MainActor @Suite("One-shot restart handoff", .serialized)
struct UpdateContinuityTests {
    private func contexts(_ run: (UpdateContinuity.Context, UpdateContinuity.Context) throws -> Void) throws {
        let domain = "app.barspace.test." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func context(_ build: Int) -> UpdateContinuity.Context {
            .init(application: domain, location: "Test.app", build: build, defaults: defaults, temporary: root)
        }
        try run(context(7), context(8))
    }

    private func seed(_ model: AppModel, _ value: String) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.enabled(.shelf).wrappedValue = true
        try #require(board.setString(value, forType: .string))
        try #require(model.shelf.capture(from: board))
    }

    private func makeHost() -> AppModel {
        let model = AppModel()
        model.enabled(.shelf).wrappedValue = true
        return model
    }

    @Test func successfulRelaunchOrSameBuildRollbackConsumesExactlyOnce() throws {
        for rollback in [false, true] {
            try contexts { prior, next in
                let old = makeHost(), new = makeHost(), third = makeHost()
                defer { old.stop(); new.stop(); third.stop() }
                try seed(old, "temporary note")
                let item = try #require(old.shelf.items.first?.id)
                old.updates.stageForVerification(old, from: prior, to: next.build)
                try #require(old.updates.allowTermination())
                old.updates.finishTermination()
                old.stop()
                let recipient = rollback ? prior : next
                try UpdateContinuity.receive(new, context: recipient)
                #expect(new.shelf.items.map(\.id) == [item])
                #expect(new.shelf.items.first?.isPinned == true)
                let output = NSPasteboard.withUniqueName()
                defer { output.releaseGlobally() }
                #expect(new.shelf.copy(item, to: output))
                #expect(output.string(forType: .string) == "temporary note")
                try UpdateContinuity.receive(third, context: recipient)
                #expect(third.shelf.items.isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath: next.root.path).isEmpty)
            }
        }
    }

    @Test func interruptedOrChangedHandoffLeavesOriginalOwnerInControl() throws {
        try contexts { prior, next in
            let old = makeHost(), other = makeHost()
            defer { old.stop(); other.stop() }
            try seed(old, "original")
            old.updates.stageForVerification(old, from: prior, to: next.build)
            try #require(old.updates.allowTermination())
            old.updates.handleAbort(NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationError.rawValue)))
            #expect(!old.updates.preparing)
            try UpdateContinuity.receive(other, context: next)
            #expect(other.shelf.items.isEmpty && old.shelf.items.count == 1)
            let attempt = try #require(try UpdateContinuity.prepare(old, context: prior, target: next.build))
            try seed(old, "later")
            #expect(throws: (any Error).self) { try attempt.arm(old) }
            attempt.cancel()
            #expect(old.shelf.items.count == 2)
            #expect(try FileManager.default.contentsOfDirectory(atPath: next.root.path).isEmpty)
        }
    }

    @Test func unsafeTransferDirectoryOrDamagedIndexCannotClearItems() throws {
        try contexts { prior, next in
            let old = makeHost()
            defer { old.stop() }
            try seed(old, "private data")
            try FileManager.default.createSymbolicLink(at: prior.root, withDestinationURL: prior.root.deletingLastPathComponent())
            #expect(throws: (any Error).self) { _ = try UpdateContinuity.prepare(old, context: prior, target: next.build) }
            try FileManager.default.removeItem(at: prior.root)
            let attempt = try #require(try UpdateContinuity.prepare(old, context: prior, target: next.build))
            let index = attempt.directory.appendingPathComponent("session")
            let bytes = try Data(contentsOf: index)
            #expect(bytes.range(of: Data("private data".utf8)) == nil)
            try bytes.dropLast().write(to: index)
            #expect(throws: (any Error).self) { try attempt.arm(old) }
            attempt.cancel()
            #expect(old.shelf.items.count == 1)
        }
    }
}

extension UpdateContinuityTests {
    @Test func otherCopyCannotConsumeOrEraseTicket() throws {
        try contexts { source, target in
            for receiver in [source, target] {
                let before = makeHost(), other = makeHost(), next = makeHost()
                defer { before.stop(); other.stop(); next.stop() }
                try seed(before, "kept for the right installation")
                let transfer = try #require(try UpdateContinuity.prepare(before, context: source, target: target.build))
                try transfer.arm(before)
                transfer.leave(before)
                let wrong = UpdateContinuity.Context(application: source.application, location: "Copy.app",
                                                     build: receiver.build, defaults: receiver.defaults,
                                                     temporary: source.root.deletingLastPathComponent())
                try UpdateContinuity.receive(other, context: wrong)
                #expect(other.shelf.items.isEmpty)
                try UpdateContinuity.receive(next, context: receiver)
                #expect(next.shelf.items.count == 1)
                #expect(receiver.defaults.object(forKey: receiver.preference) == nil)
            }
        }
    }

    @Test func failuresOfOneResourceDoNotPreventTheOtherFromRestoring() throws {
        try contexts { source, target in
            for failure: AwakeFailure? in [.denied, .notConfirmed, nil] {
                let oldPower = TestAwakePower(), nextPower = TestAwakePower()
                let before = AppModel(verificationAwake: AwakeController(power: oldPower, lid: { .unknown }))
                let next = AppModel(verificationAwake: AwakeController(power: nextPower, lid: { .unknown }))
                defer { before.stop(); next.stop() }
                for app in [before, next] {
                    app.enabled(.shelf).wrappedValue = true
                    app.enabled(.awake).wrappedValue = true
                }
                try seed(before, "mixed")
                before.awake.start(.system, minutes: 0)
                let transfer = try #require(try UpdateContinuity.prepare(before, context: source, target: target.build))
                try transfer.arm(before)
                // Hold the old directory lock for one attempt in the clipboard failure case.
                if failure != nil { transfer.leave(before) }
                nextPower.refusal = failure
                let receipt = transfer.directory.appendingPathComponent("awake-received")
                if failure == nil {
                    // A broken link makes an exclusive receipt write fail even as root.
                    try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL:
                        transfer.directory.appendingPathComponent("missing"))
                }
                let retry = try #require(try UpdateContinuity.receive(next, context: target))
                #expect(next.awake.running == (failure == nil))
                #expect(next.shelf.items.count == (failure == nil ? 0 : 1))
                if failure == nil {
                    #expect(next.shelf.awaitingUpdateItems)
                    try FileManager.default.removeItem(at: receipt)
                    #expect(try !retry.claimAvailable(next))
                    #expect(FileManager.default.fileExists(atPath: receipt.path))
                    let board = NSPasteboard.withUniqueName()
                    defer { board.releaseGlobally() }
                    try #require(board.setString("another clipboard", forType: .string))
                    #expect(!next.shelf.capture(from: board))
                    #expect(!next.shelf.acceptFiles([transfer.directory]))
                    #expect(next.shelf.items.isEmpty)
                    transfer.leave(before)
                }
                nextPower.refusal = nil
                #expect(try retry.claimAvailable(next))
                #expect(next.awake.running && next.shelf.items.count == 1)
                #expect(nextPower.acquired == [.system])
                #expect(target.defaults.object(forKey: target.preference) == nil)
            }
        }
    }
}


extension UpdateContinuityTests {
    @Test func missingIndexExpiresEvenWithoutPayload() throws {
        try contexts { source, target in
            let old = makeHost(), recipient = makeHost()
            defer { old.stop(); recipient.stop() }
            try seed(old, "temporary")
            let transfer = try #require(try UpdateContinuity.prepare(old, context: source, target: target.build))
            try transfer.arm(old)
            let data = try #require(source.defaults.data(forKey: source.preference))
            try FileManager.default.removeItem(at: transfer.directory)
            #expect(throws: (any Error).self) { _ = try UpdateContinuity.receive(recipient, context: target) }
            #expect(source.defaults.data(forKey: source.preference) == data)
            var stale = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            stale["boot"] = UUID().uuidString
            let expired = try PropertyListSerialization.data(fromPropertyList: stale, format: .binary, options: 0)
            source.defaults.set(expired, forKey: source.preference)
            let next = try #require(try UpdateContinuity.prepare(old, context: source, target: target.build))
            next.cancel()
            #expect(source.defaults.object(forKey: source.preference) == nil)
            #expect(old.shelf.items.count == 1)
        }
    }
}
