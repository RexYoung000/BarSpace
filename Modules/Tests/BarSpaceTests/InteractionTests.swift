import BarSpaceCore
import BarSpaceSystem
import CoreGraphics
import Foundation
import Testing

@Suite("擦拭、上限与提醒")
struct InteractionTests {
    @Test func validChargeLimitDoesNotExplainChargingByItself() {
        let useEnglish = Bundle.preferredLocalizations(from: ["zh-Hans", "en"],
                                                      forPreferences: Locale.preferredLanguages).first == "en"
        var battery = BatteryInfo()
        battery.charge = .init(value: 100)
        battery.state = .paused
        #expect(battery.explanation(watts: 0)?.contains(useEnglish ? "limit is off" : "上限已解除") == true)
        #expect(battery.explanation(watts: 0)?.contains(useEnglish ? "hasn’t reported a reason" : "未报告具体原因") == true)
        battery.charge = .init(value: 95)
        #expect(battery.explanation(watts: nil)?.contains(useEnglish ? "hasn’t reported a reason" : "未报告具体原因") == true)
        battery.state = .limited
        #expect(battery.explanation(watts: 0)?.contains("95%") == true)
        battery.state = .charging
        #expect(battery.explanation(watts: 0)?.contains(useEnglish ? "near 0 W" : "接近 0 W") == true)
        #expect(battery.explanation(watts: 17.74) == nil)
        battery.state = .onBattery
        #expect(battery.explanation(watts: -9) == nil)
    }

    @Test func holdDisplayUsesCurrentFrameAndRestartsAtZero() {
        var session = WipeSession(.minute, now: 100)
        #expect(WipeSession.holdFraction(pressedAt: nil, now: 101) == 0)
        session.escape(down: true, repeated: false, now: 101)
        let start = session.pressedAt
        for frame in 0 ... 360 {
            let now = 101 + Double(frame) / 120
            let fraction = WipeSession.holdFraction(pressedAt: start, now: now)
            #expect(abs(fraction - Double(frame) / 360) < 1e-10)
            #expect(fraction == session.holdFraction(now))
        }
        #expect(WipeSession.holdFraction(pressedAt: start, now: 100) == 0)
        #expect(WipeSession.holdFraction(pressedAt: start, now: 110) == 1)
        #expect(WipeSession.holdFraction(pressedAt: start, now: .nan) == 0)
        session.escape(down: false, repeated: false, now: 103.999)
        #expect(session.active && session.holdFraction(104) == 0)
        session.escape(down: true, repeated: false, now: 105)
        session.escape(down: true, repeated: true, now: 106)
        #expect(session.pressedAt == 105 && session.holdFraction(106.5) == 0.5)
        session.tick(108)
        #expect(session.exit == .escape && session.holdFraction(108) == 0)
    }

    @Test func delayedReleaseMustPrecedeNextStart() throws {
        var control = WipeLifecycle()
        let attempt = control.begin()
        let first = try #require(attempt)
        let active = control.acceptProgress(first)
        let stop = control.requestStop()
        let duplicate = control.begin()
        let lateFrame = control.acceptProgress(first)
        #expect(active && stop && duplicate == nil && !lateFrame)
        #expect(control.busy && control.state == .stopping(first))
        let wrong = control.didRelease(UUID())
        #expect(!wrong && control.busy)
        let valid = control.didRelease(first)
        #expect(valid && !control.busy)
        let nextAttempt = control.begin()
        let next = try #require(nextAttempt)
        let stale = control.didRelease(first)
        #expect(!stale && control.state == .starting(next))
        let cancelBeforeFirstFrame = control.requestStop()
        let blockedFrame = control.acceptProgress(next)
        #expect(cancelBeforeFirstFrame && !blockedFrame && control.busy)
        let final = control.didRelease(next)
        #expect(final && !control.busy)
    }

    @Test func noEventTapCreated() throws {
        let escape = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        let letter = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        for duration in WipeDuration.allCases {
            var session = WipeSession(duration, now: 15)
            #expect(session.remaining(15) == duration.rawValue)
            #expect(session.remaining(15.99) == duration.rawValue)
            #expect(session.remaining(16) == duration.rawValue - 1)
            for kind: CGEventType in [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown,
                                       .mouseMoved, .scrollWheel, .leftMouseDragged, .otherMouseDown] {
                let blocked = WipeEventFilter.consume(kind, letter, now: 16, in: &session)
                #expect(blocked)
            }
            #expect(session.pressedAt == nil)
            _ = WipeEventFilter.consume(.keyDown, escape, now: 16, in: &session)
            session.tick(18.999)
            #expect(session.active)
            _ = WipeEventFilter.consume(.keyUp, escape, now: 18.999, in: &session)
            #expect(session.pressedAt == nil)
            session.tick(20)
            #expect(session.active)
            _ = WipeEventFilter.consume(.keyDown, escape, now: 21, in: &session)
            session.escape(down: true, repeated: true, now: 23)
            #expect(session.holdFraction(22.5) == 0.5)
            session.tick(24)
            #expect(session.exit == .escape)
            session.end(.elapsed)
            #expect(session.exit == .escape)
            let ignored = WipeEventFilter.consume(.keyDown, escape, now: 25, in: &session)
            #expect(!ignored)
        }
    }

    @Test func inactivityAndInterruption() throws {
        let event = try #require(CGEvent(source: nil))
        for duration in WipeDuration.allCases {
            var wipe = WipeSession(duration, now: 10)
            let deadline = 10 + Double(duration.rawValue)
            wipe.tick(deadline - 0.1)
            #expect(wipe.remaining(deadline - 0.1) == 1)
            wipe.tick(deadline)
            #expect(wipe.remaining(deadline) == 0)
            #expect(wipe.exit == .elapsed)
            for kind: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
                var interrupted = WipeSession(duration, now: 0)
                _ = WipeEventFilter.consume(kind, event, now: 1, in: &interrupted)
                #expect(interrupted.exit == .interrupted)
            }
        }
        for bit in 0..<64 where WipeEventFilter.required & (CGEventMask(1) << bit) != 0 {
            let partial = WipeEventFilter.requested & ~(CGEventMask(1) << bit)
            #expect(!WipeEventFilter.complete(mask: partial))
        }
        #expect(WipeEventFilter.complete(mask: WipeEventFilter.required))
        #expect(!WipeEventFilter.complete(mask: WipeEventFilter.required & ~WipeEventFilter.gestureMask))
        #expect(!WipePermissions(accessibility: true, input: true, secureInput: true).ready)
        #expect(!WipePermissions(accessibility: false, input: true).ready)
    }

    private final class FakeCharge: ChargeBackend, @unchecked Sendable {
        let lock = NSLock()
        var current = 95
        var writes: [Int] = []
        var reject = false
        var cancelOnRead = false
        var accept = true
        func read() -> ChargeLimitState {
            if cancelOnRead { withUnsafeCurrentTask { $0?.cancel() } }
            return lock.withLock { .init(value: current, supported: [80,85,90,95,100]) }
        }
        func apply(_ value: Int) throws {
            try lock.withLock {
                writes.append(value)
                if reject { throw ChargeError.rejected("失败") }
                if accept { current = value }
            }
        }
    }

    @Test func cancellationBeforeSystemCall() async {
        let backend = FakeCharge()
        backend.cancelOnRead = true
        let job = Task.detached { try ChargeTransaction.commit(85, expected: 95, via: backend) }
        do { _ = try await job.value; Issue.record("取消应阻止后续写入") }
        catch { #expect(error is CancellationError) }
        #expect(backend.writes.isEmpty)
    }

    @Test func onlyCommitLastRequestedStep() throws {
        let state = ChargeLimitState(value: 95, supported: [80, 85, 90, 95, 100])
        var draft = ChargeDraft()
        draft.begin(state)
        #expect(draft.value == 95)
        draft.move(to: 2)
        draft.move(to: 4)
        draft.move(to: 1.2)
        draft.move(to: .infinity)
        #expect(draft.value == 85)
        let finished = draft.finish()
        let request = try #require(finished)
        #expect(request.expected == 95 && request.target == 85)
        let repeated = draft.finish()
        #expect(repeated == nil)
        draft.begin(state)
        draft.step(-1)
        draft.step(-1)
        draft.cancel()
        let cancelled = draft.finish()
        #expect(cancelled == nil && !draft.active)
        draft.begin(ChargeLimitState())
        draft.step(-1)
        #expect(!draft.active)
        draft.begin(state)
        draft.step(1)
        draft.step(1)
        let final = draft.finish()
        #expect(final?.target == 100)
    }

    @Test func keyboardCancelPreventsAutoRepeatAndLateKeyUp() {
        let state = ChargeLimitState(value: 95, supported: [80, 85, 90, 95, 100])
        var draft = ChargeDraft()
        draft.press(.left, repeating: false, in: state)
        draft.press(.left, repeating: true, in: state)
        #expect(draft.value == 85 && draft.keyboardActive)
        draft.cancel()
        for _ in 0..<50 { draft.press(.left, repeating: true, in: state) }
        let late = draft.release(.left)
        #expect(late == nil && !draft.keyboardActive && !draft.active)
        draft.press(.right, repeating: false, in: state)
        draft.press(.left, repeating: true, in: state)
        let wrongRelease = draft.release(.left)
        #expect(wrongRelease == nil && draft.value == 100)
        let proper = draft.release(.right)
        #expect(proper?.expected == 95 && proper?.target == 100)
        let duplicate = draft.release(.right)
        #expect(duplicate == nil && !draft.active)
    }

    @Test func overlappingArrowsCommitOnceAndCannotFinishPointerDrag() {
        let state = ChargeLimitState(value: 95, supported: [80, 85, 90, 95, 100])
        var draft = ChargeDraft()
        draft.press(.left, repeating: false, in: state)
        draft.press(.down, repeating: false, in: state)
        let first = draft.release(.left)
        #expect(first == nil && draft.value == 85 && draft.keyboardActive)
        draft.press(.left, repeating: true, in: state)
        let last = draft.release(.down)
        #expect(last?.target == 85 && !draft.active)
        draft.begin(state)
        draft.move(to: 0)
        draft.press(.up, repeating: false, in: state)
        let arrow = draft.release(.up)
        #expect(arrow == nil && draft.value == 80 && !draft.keyboardActive)
        let drag = draft.finish()
        #expect(drag?.target == 80 && drag?.expected == 95)
    }

    @Test func commitOnlyAfterVerification() throws {
        let backend = FakeCharge()
        _ = try ChargeTransaction.commit(95, expected: 95, via: backend)
        #expect(throws: ChargeError.unsupported) { try ChargeTransaction.commit(88, expected: 95, via: backend) }
        #expect(throws: ChargeError.changed) { try ChargeTransaction.commit(80, expected: 85, via: backend) }
        #expect(backend.writes.isEmpty)
        let stored = try ChargeTransaction.commit(90, expected: 95, via: backend)
        #expect(stored.value == 90)
        backend.accept = false
        #expect(throws: ChargeError.mismatch) { try ChargeTransaction.commit(95, expected: 90, via: backend) }
        backend.reject = true
        #expect(throws: ChargeError.rejected("失败")) { try ChargeTransaction.commit(80, expected: 90, via: backend) }
        #expect(backend.writes == [90, 95, 80])
    }

    @Test func suppliedLevelAndRuntimeBoundaries() {
        func supply(_ n: Double) -> Supply {
            Supply.classify(connected: true, charging: false, full: false,
                            level: n, limit: 95, drawingWhileConnected: false)
        }
        #expect(supply(94) == .paused)
        #expect(supply(94.99) == .paused)
        #expect(supply(95) == .limited)
        #expect(supply(96) == .limited)
        #expect(supply(100) == .charged)
        #expect(BatteryInfo.remainingRuntime(321, connected: true, charging: false) == nil)
        #expect(BatteryInfo.remainingRuntime(321, connected: false, charging: true) == nil)
        #expect(BatteryInfo.remainingRuntime(321, connected: false, charging: nil) == nil)
        #expect(BatteryInfo.remainingRuntime(321, connected: false, charging: false) == 321)
        let small = PowerFlow(connected: true, charging: false, signedWatts: nil, batteryMagnitude: 0.8, input: 11)
        #expect(small.watts == nil)
        let zero = PowerFlow(connected: true, charging: false, signedWatts: 0, batteryMagnitude: 0, input: 11)
        #expect(zero.watts == 0)
        let drain = PowerFlow(connected: true, charging: false, signedWatts: -12, batteryMagnitude: 12, input: 0)
        #expect(drain.drawingWhileConnected && drain.watts == -12)
    }

    @Test func powerNotices() {
        var prefs = Preferences()
        #expect(!IslandNotice.copied.allowed(in: prefs))
        #expect(IslandNotice.copyFailed.allowed(in: prefs))
        prefs.setEnabled(.wechat, false)
        #expect(!IslandNotice.copyFailed.allowed(in: prefs))
        var info = BatteryInfo()
        info.present = true
        info.plugged = false
        #expect(IslandNotice.power(from: nil, to: info) == nil)
        var connected = info
        connected.plugged = true
        connected.adapterWatts = 140
        connected.state = .charging
        connected.charge = .init(value: 95)
        #expect(IslandNotice.power(from: info, to: connected) == .powerConnected(140))
        var limited = connected
        limited.charge = .init(value: 95)
        limited.state = .limited
        #expect(IslandNotice.power(from: connected, to: limited) == .reachedLimit(95))
        #expect(IslandNotice.power(from: limited, to: limited) == nil)
        connected.charge = .init(value: 90)
        #expect(IslandNotice.power(from: connected, to: limited) == nil)
        prefs.island.enabled = false
        #expect(!IslandNotice.reachedLimit(95).allowed(in: prefs))
    }
}
