import AppKit
import BarSpaceCore
import BarSpaceSystem
import Testing

/// An in-memory driver for every automated UI/lifecycle test. No live power changes.
@MainActor final class TestAwakePower: AwakePreventing {
    var acquired = [AwakeMode]()
    var releases = 0
    var duration: TimeInterval?
    var held: AwakeMode?
    var refusal: AwakeFailure?
    var releaseFailed = false
    var rollbackFailed = false
    var releaseAttempts = 0
    func acquire(_ mode: AwakeMode, seconds: TimeInterval) throws {
        if let refusal { throw refusal }
        guard held == nil else { throw AwakeFailure.busy }
        held = mode
        acquired.append(mode)
        duration = seconds
        if rollbackFailed { throw AwakeFailure.release }
    }
    func confirms(_ mode: AwakeMode) -> Bool { held == mode }
    func release() throws {
        releaseAttempts += 1
        if releaseFailed { throw AwakeFailure.release }
        if held != nil { releases += 1 }
        held = nil
    }
}

@Suite("睡眠模式会话", .serialized)
@MainActor struct AwakeControllerTests {
    @Test func onlyTheLastMatchingWakeResumesTheHost() {
        var pause = HostSuspension()
        pause.receive(NSWorkspace.screensDidSleepNotification)
        pause.receive(NSWorkspace.willSleepNotification)
        pause.receive(NSWorkspace.screensDidSleepNotification)
        pause.receive(NSWorkspace.sessionDidResignActiveNotification)
        pause.receive(NSWorkspace.didWakeNotification)
        #expect(pause.paused)
        pause.receive(NSWorkspace.screensDidWakeNotification)
        pause.receive(NSWorkspace.didWakeNotification)
        #expect(pause.paused)
        pause.receive(NSWorkspace.sessionDidBecomeActiveNotification)
        #expect(!pause.paused)
        pause.receive(NSWorkspace.willSleepNotification)
        pause.receive(NSWorkspace.didWakeNotification)
        #expect(!pause.paused)
    }

    @Test func invalidDraftBlocksAllEntryPointsAndPrefixesAreNeverSaved() throws {
        let driver = TestAwakePower()
        let service = AwakeController(power: driver, lid: { .unknown })
        let model = AppModel(verificationAwake: service)
        defer { model.stop() }
        model.start()
        model.enabled(.awake).wrappedValue = true
        for text in ["", "0", "00", "-3", "a", "12.5", "2 ", "1441", "99999"] {
            model.editAwakeDuration(text)
            model.openTool(.awake, at: .island)
            model.toggleAwake()
            #expect(driver.acquired.isEmpty && service.issue == .invalidDuration)
            #expect(model.prefs.awakeMinutes == 0 && model.nextAwakeMinutes == nil)
        }
        model.editAwakeDuration(nil)
        #expect(model.nextAwakeMinutes == 0 && service.state == .idle)
        model.chooseAwakeDuration(30)
        for text in ["1", "15", "150", "1500"] {
            model.editAwakeDuration(text)
            #expect(model.prefs.awakeMinutes == 30)
        }
        model.openTool(.awake, at: .island)
        #expect(driver.acquired.isEmpty)
        model.editAwakeDuration(nil)
        #expect(model.nextAwakeMinutes == 30)
        model.editAwakeDuration("137")
        #expect(model.commitAwakeDuration())
        #expect(model.prefs.awakeMinutes == 137 && model.awakeDraft == nil)
        model.editAwakeDuration("1440")
        model.openTool(.awake, at: .island)
        #expect(driver.acquired == [.system] && driver.duration == 86_400)
        #expect(model.prefs.awakeMinutes == 1440 && model.awakeDraft == nil)
        model.editAwakeDuration("1")
        #expect(model.awakeDraft == nil)
        model.toggleAwake()
        #expect(driver.releases == 1)
        var bad = model.prefs
        bad.awakeMinutes = 20_000
        let stored = try PreferencesFile.decode(PreferencesFile(bad).data())
        model.change { $0 = stored }
        model.openTool(.awake, at: .island)
        #expect(driver.acquired == [.system] && service.issue == .invalidDuration)
        model.chooseAwakeDuration(1)
        model.toggleAwake()
        #expect(driver.duration == 60 && service.running)
    }

    @Test func failedAcquisitionRollbackRetriesWithoutWindows() async throws {
        let driver = TestAwakePower()
        driver.rollbackFailed = true
        driver.releaseFailed = true
        let service = AwakeController(power: driver, lid: { .unknown }, checkInterval: .milliseconds(20))
        service.start(.system, minutes: 0)
        #expect(service.session == nil && service.needsStop && service.state == .releasing)
        #expect(service.state.label == expectedLabel("正在确认停止", "Verifying release"))
        service.start(.display, minutes: 5)
        #expect(driver.acquired == [.system])
        let failureLimit = ContinuousClock.now + .seconds(2)
        while driver.releaseAttempts == 0 && ContinuousClock.now < failureLimit {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(driver.releaseAttempts > 0 && driver.held == .system && service.state == .releasing)
        // The next automatic retry can succeed only after clearing the fault.
        let failedAttempts = driver.releaseAttempts
        driver.releaseFailed = false
        let retryLimit = ContinuousClock.now + .seconds(2)
        while service.needsStop && ContinuousClock.now < retryLimit {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(failedAttempts > 0 && driver.releaseAttempts > failedAttempts)
        #expect(driver.held == nil && driver.releases == 1 && driver.acquired == [.system])
        #expect(!service.needsStop && service.issue == .notConfirmed && service.message == nil)
    }

    @Test func timerCanExpireAndRetryWithoutSamplingOrManualRefresh() async throws {
        let driver = TestAwakePower()
        let base = ContinuousClock.now, clock = TestClock(base)
        let service = AwakeController(power: driver, now: { clock.value },
            lid: { .unknown }, checkInterval: .milliseconds(30))
        service.start(.system, minutes: 1)
        driver.releaseFailed = true
        clock.value = base + .seconds(62)
        let failureLimit = ContinuousClock.now + .seconds(2)
        while driver.releaseAttempts == 0 && ContinuousClock.now < failureLimit {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(service.state == .releasing && driver.held == .system)
        // The next automatic retry can succeed only after clearing the fault.
        let failedAttempts = driver.releaseAttempts
        driver.releaseFailed = false
        let retryLimit = ContinuousClock.now + .seconds(2)
        while service.needsStop && ContinuousClock.now < retryLimit {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(failedAttempts > 0 && driver.releaseAttempts > failedAttempts)
        #expect(driver.releases == 1 && service.state == .idle)
        #expect(service.message == L10n.text("Awake.expired"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BARSPACE_TIMER_MINUTE"] == "1"))
    func oneRealMinuteWithTheProductionTimerAndNoWindows() async throws {
        let driver = TestAwakePower()
        let service = AwakeController(power: driver, lid: { .unknown })
        let start = ContinuousClock.now
        service.start(.system, minutes: 1)
        try await Task.sleep(for: .seconds(58))
        #expect(driver.held == .system && service.running)
        while service.needsStop && ContinuousClock.now - start < .seconds(65) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .seconds(60) && elapsed < .seconds(65))
        #expect(driver.held == nil && driver.releases == 1 && service.message == L10n.text("Awake.expired"))
        print("AWAKE-TIMER", elapsed, "acquired", driver.acquired.count, "released", driver.releases)
    }

    @Test func launchEnableAndNavigationDoNotStartSessions() throws {
        let driver = TestAwakePower()
        let service = AwakeController(power: driver, lid: { .sleepsOnClose })
        let model = AppModel(verificationAwake: service)
        defer { model.stop() }
        try #require(model.testing)
        model.start()
        model.toggleAwake()
        #expect(!service.running && driver.acquired.isEmpty)
        model.enabled(.awake).wrappedValue = true
        model.change { $0.awakeMinutes = 120; $0.awakeMode = .display }
        model.openTool(.awake, at: .shortcuts)
        model.openTool(.awake, at: .contextMenu)
        model.refreshStatus()
        #expect(driver.acquired.isEmpty)
        model.openTool(.awake, at: .island)
        #expect(driver.acquired == [.display] && driver.duration == 7200)
        #expect(service.running && service.policy == .sleepsOnClose)
        model.shown(.awake, .island).wrappedValue = false
        model.openTool(.awake, at: .island)
        #expect(service.running && driver.releases == 0)
        model.enabled(.awake).wrappedValue = false
        #expect(!service.running && driver.releases == 1)
        model.enabled(.awake).wrappedValue = true
        #expect(!service.running && model.prefs.awakeMinutes == 120 && model.prefs.awakeMode == .display)
    }

    @Test func screenLockSensorShutdownAndResumeKeepManualSession() throws {
        let driver = TestAwakePower()
        let service = AwakeController(power: driver, lid: { .unknown })
        let model = AppModel(verificationAwake: service)
        defer { model.stop() }
        try #require(model.testing)
        model.start()
        model.change { p in
            for id in PluginID.metrics { p.setEnabled(id, false) }
            p.setEnabled(.awake, true)
        }
        model.toggleAwake()
        #expect(driver.held == .system && driver.duration == 0 && service.remaining == L10n.text("Awake.manual"))
        service.start(.display, minutes: 1)
        #expect(driver.acquired == [.system])
        model.suspend()
        #expect(service.running && driver.releases == 0)
        model.resume()
        #expect(driver.acquired == [.system] && service.running && service.policy == .unknown)
        model.stop()
        model.stop()
        #expect(driver.releases == 1 && !service.needsStop)
    }

    @Test func monotonicDeadlineOnWakeStopsOnlyTheCurrentSession() {
        let base = ContinuousClock.now
        let clock = TestClock(base)
        let driver = TestAwakePower()
        let service = AwakeController(power: driver, now: { clock.value }, lid: { .noSleepReported })
        let model = AppModel(verificationAwake: service)
        defer { model.stop() }
        model.start()
        model.change { $0.setEnabled(.awake, true); $0.awakeMinutes = 1 }
        model.toggleAwake()
        #expect(service.remaining?.contains("00:01:00") == true)
        clock.value = base.advanced(by: .milliseconds(59_999))
        service.refresh()
        #expect(service.running && service.remaining?.contains("00:00:01") == true)
        model.suspend()
        clock.value = base.advanced(by: .seconds(90))
        model.resume()
        #expect(!service.running && service.message == L10n.text("Awake.expired"))
        #expect(driver.releases == 1)
        model.toggleAwake()
        service.refresh()
        #expect(service.running && driver.acquired == [.system, .system])
        model.toggleAwake()
        #expect(driver.releases == 2 && service.message == L10n.text("Awake.stopped"))
    }

    @Test func lostOrRejectedRequestDoesNotClaimProtection() {
        let driver = TestAwakePower()
        let service = AwakeController(power: driver)
        service.start(.display, minutes: -1)
        #expect(service.issue == .invalidDuration && driver.acquired.isEmpty)
        driver.refusal = .denied
        service.start(.display, minutes: 15)
        #expect(service.issue == .denied && !service.running)
        driver.refusal = nil
        service.start(.system, minutes: 0)
        driver.held = nil
        service.refresh()
        #expect(!service.running && !service.needsStop && service.issue == .notConfirmed)
        #expect(service.message == nil && service.failureText != nil)
    }

    @Test func cannotDisablePluginWhenReleaseHasNotBeenConfirmed() throws {
        let driver = TestAwakePower()
        let service = AwakeController(power: driver)
        let model = AppModel(verificationAwake: service)
        defer { model.stop() }
        try #require(model.testing)
        model.start()
        model.enabled(.awake).wrappedValue = true
        model.toggleAwake()
        driver.releaseFailed = true
        model.enabled(.awake).wrappedValue = false
        #expect(model.prefs.isEnabled(.awake) && model.errorMessage != nil)
        #expect(service.needsStop && !service.running && service.issue == .release)
        #expect(service.state == .releasing && model.awakeActionHint == L10n.text("Awake.retryStop"))
        model.toggleAwake()
        #expect(driver.acquired.count == 1)
        driver.releaseFailed = false
        model.enabled(.awake).wrappedValue = false
        #expect(!service.needsStop && driver.releases == 1 && !model.prefs.isEnabled(.awake))
        #expect(service.state == .idle && service.state.label == L10n.text("Awake.idle"))
    }

    @Test func isolatedLaunchNeverTakesAnAssertionOrBlanksDisplay() throws {
        let model = AppModel()
        defer { model.stop() }
        try #require(model.testing)
        model.start()
        model.enabled(.awake).wrappedValue = true
        model.toggleAwake()
        #expect(!model.awake.running && model.awake.issue == .isolated)
        model.awake.turnOffDisplay()
        #expect(!model.awake.requestingDisplaySleep)
    }
    @Test func clipboardWatchDoesNotRequestPowerOrSendAnApplicationPath() {
        let uuid = UUID().uuidString
        let directory = URL(fileURLWithPath: "/fixture/").appendingPathComponent(uuid)
        let limit: UInt64 = 180_000_000_000
        let args = AwakeUpdateBridge.arguments(for: nil, until: limit, directory: directory)
        #expect(args == ["--awake-update", "none", "0", String(limit), uuid])
        #expect(args.count + 1 == 6) // argv also includes the executable
        for end: UInt64? in [nil, 15_000_000_000, 300_000_000_000] {
            let session = AwakeUpdateSession(mode: .system, deadline: end)
            let args = AwakeUpdateBridge.arguments(for: session, until: limit, directory: directory)
            #expect(args == ["--awake-update", "system", String(min(end ?? limit, limit)), String(limit), uuid])
        }
    }

    @Test func invalidWatchDirectoryRefusesBeforeLaunchingAnyHelper() {
        let invalid = URL(fileURLWithPath: "/fixture/").appendingPathComponent(UUID().uuidString)
        #expect(throws: AwakeFailure.denied) {
            try AwakeUpdateBridge.start(nil, directory: invalid)
        }
    }

    @Test func updatePreservesDeadlineAcrossControllersWithoutRestartingTimer() throws {
        let oldDriver = TestAwakePower(), newDriver = TestAwakePower()
        let base = ContinuousClock.now
        let clock = TestClock(base)
        let old = AwakeController(power: oldDriver, now: { clock.value },
                                  updateNow: { 20_000_000_000 }, lid: { .unknown })
        old.start(.display, minutes: 1)
        #expect(!old.updateBusy)
        let snapshot = try #require(try old.snapshotForUpdate())
        #expect(snapshot == AwakeUpdateSession(mode: .display, deadline: 80_000_000_000))
        let data = try JSONEncoder().encode(snapshot)
        let restored = try JSONDecoder().decode(AwakeUpdateSession.self, from: data)
        #expect(restored == snapshot && oldDriver.held == .display)
        clock.value = base + .milliseconds(42_250)
        let next = AwakeController(power: newDriver, now: { clock.value },
                                   updateNow: { 62_250_000_000 }, lid: { .unknown })
        try next.restoreAfterUpdate(restored)
        #expect(newDriver.duration == 17.75 && newDriver.held == .display)
        #expect(try next.snapshotForUpdate() == snapshot)
        #expect(throws: AwakeFailure.busy) { try next.restoreAfterUpdate(restored) }
        #expect(newDriver.acquired == [.display])
        old.stop()
        #expect(try old.snapshotForUpdate() == nil)
        clock.value = base + .seconds(60)
        next.refresh()
        #expect(newDriver.releases == 1 && !next.needsStop)
    }

    @Test func manualUpdateIsExplicitAndOrdinaryRestartStaysIdle() throws {
        let driver = TestAwakePower()
        let old = AwakeController(power: driver, lid: { .unknown })
        old.start(.system, minutes: 0)
        let snapshot = try #require(try old.snapshotForUpdate())
        let data = try PropertyListEncoder().encode(snapshot)
        let decoded = try PropertyListDecoder().decode(AwakeUpdateSession.self, from: data)
        #expect(decoded == snapshot && decoded.deadline == nil)
        old.stop()
        let next = AwakeController(power: driver, lid: { .unknown })
        #expect(try next.snapshotForUpdate() == nil)
        #expect(!next.running && driver.held == nil)
        try next.restoreAfterUpdate(decoded)
        #expect(next.running && driver.duration == 0 && driver.held == .system)
        next.stop()
        #expect(driver.releases == 2)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AwakeUpdateSession.self, from: Data(#"{"mode":"system"}"#.utf8))
        }
    }

    @Test func expiredOrInvalidUpdateNeverAcquiresAndLastFractionStillExpires() throws {
        let driver = TestAwakePower()
        let base = ContinuousClock.now, tick: UInt64 = 100_000_000_000
        let clock = TestClock(base)
        let service = AwakeController(power: driver, now: { clock.value },
                                      updateNow: { tick }, lid: { .unknown })
        for past in [tick - 1, tick] {
            try service.restoreAfterUpdate(.init(mode: .system, deadline: past))
        }
        #expect(throws: AwakeFailure.invalidDuration) {
            try service.restoreAfterUpdate(.init(mode: .display, deadline: .max))
        }
        #expect(driver.acquired.isEmpty && !service.needsStop)
        try service.restoreAfterUpdate(.init(mode: .display, deadline: tick + 250_000_000))
        #expect(driver.duration == 1 && service.running)
        clock.value = base + .milliseconds(250)
        #expect(try service.snapshotForUpdate() == nil)
        #expect(driver.releases == 1 && !service.needsStop)
    }

    @Test func updateRefusesLostOrReleasingAssertionAndDoesNotStopOldOwner() throws {
        let driver = TestAwakePower()
        let old = AwakeController(power: driver, lid: { .unknown })
        old.start(.system, minutes: 0)
        let snapshot = try #require(try old.snapshotForUpdate())
        let failedDriver = TestAwakePower()
        failedDriver.refusal = .denied
        let newOwner = AwakeController(power: failedDriver, lid: { .unknown })
        #expect(throws: AwakeFailure.denied) { try newOwner.restoreAfterUpdate(snapshot) }
        #expect(!newOwner.running && newOwner.issue == .denied)
        #expect(old.running && driver.releases == 0 && driver.held == .system)
        driver.held = nil
        #expect(throws: AwakeFailure.notConfirmed) { try old.snapshotForUpdate() }
        driver.held = .system
        driver.releaseFailed = true
        #expect(!old.stop())
        #expect(old.updateBusy)
        #expect(throws: AwakeFailure.busy) { try old.snapshotForUpdate() }
        driver.releaseFailed = false
        #expect(old.stop())
        #expect(!old.updateBusy && driver.releases == 1)
    }

    @Test func updateAcquisitionRollbackKeepsBlockingUntilRelease() throws {
        let driver = TestAwakePower()
        driver.rollbackFailed = true
        driver.releaseFailed = true
        let service = AwakeController(power: driver, lid: { .unknown })
        #expect(throws: AwakeFailure.release) {
            try service.restoreAfterUpdate(.init(mode: .system, deadline: nil))
        }
        #expect(service.updateBusy && service.needsStop && !service.running)
        #expect(throws: AwakeFailure.busy) { try service.snapshotForUpdate() }
        driver.releaseFailed = false
        service.refresh()
        #expect(!service.needsStop && !service.updateBusy && driver.held == nil)
    }

    private final class TestClock {
        var value: ContinuousClock.Instant
        init(_ instant: ContinuousClock.Instant) { value = instant }
    }
}
