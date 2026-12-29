import BarSpaceCore
import BarSpaceSystem
import Foundation
import Observation

/// CLOCK_MONOTONIC_RAW counts nanoseconds across sleep on macOS. Only the
/// update transaction carries this value, never preferences or a wall date.
struct AwakeUpdateSession: Codable, Equatable, Sendable {
    let mode: AwakeMode
    let deadline: UInt64?

    static var now: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    init(mode: AwakeMode, deadline: UInt64?) {
        self.mode = mode
        self.deadline = deadline
    }

    // A missing deadline must never turn a damaged timer into a manual session.
    private enum CodingKeys: CodingKey { case mode, deadline }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decode(AwakeMode.self, forKey: .mode)
        deadline = try values.decode(UInt64?.self, forKey: .deadline)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(mode, forKey: .mode)
        try values.encode(deadline, forKey: .deadline)
    }
}

/// The host owns one session even when every window is closed or sampling is paused.
/// No status or deadline is serialized with preferences.
@MainActor @Observable final class AwakeController {
    struct Session: Equatable {
        let update: AwakeUpdateSession
        var mode: AwakeMode { update.mode }
        let deadline: ContinuousClock.Instant?
    }
    enum State: Equatable {
        case idle, running, releasing, failed
        var label: String {
            switch self {
            case .idle: L10n.text("Awake.idle")
            case .running: L10n.text("Awake.running")
            case .releasing: L10n.text("Awake.pendingStop")
            case .failed: L10n.text("Awake.failed")
            }
        }
        var symbol: String {
            switch self {
            case .idle: PluginID.awake.symbol
            case .running: "cup.and.saucer.fill"
            case .releasing, .failed: "exclamationmark.circle"
            }
        }
    }
    private enum End { case manual, expired, unconfirmed }

    private(set) var session: Session?
    private(set) var issue: AwakeFailure?
    private(set) var message: String?
    private(set) var policy = LidPolicy.unknown
    private(set) var displayError = false
    private(set) var requestingDisplaySleep = false
    var running: Bool { session != nil && issue == nil }
    var needsStop: Bool { session != nil || issue == .release }
    var updateBusy: Bool { requestingDisplaySleep || issue == .release }
    var state: State {
        if issue == .release { return .releasing }
        if issue != nil { return .failed }
        return running ? .running : .idle
    }
    @ObservationIgnored private let power: (any AwakePreventing)?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private let updateNow: () -> UInt64
    @ObservationIgnored private let readLid: () -> LidPolicy
    @ObservationIgnored private let checkInterval: Duration
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var pendingEnd: End?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var displayTask: Process?
    @ObservationIgnored private var displayTimeout: Task<Void, Never>?
    @ObservationIgnored var onStateChange: (() -> Void)?

    init(power: (any AwakePreventing)?, now: @escaping () -> ContinuousClock.Instant = { .now },
         updateNow: @escaping () -> UInt64 = { AwakeUpdateSession.now },
         lid: @escaping () -> LidPolicy = { LidPolicy.read() }, checkInterval: Duration = .seconds(5)) {
        self.power = power
        self.now = now
        self.updateNow = updateNow
        self.checkInterval = checkInterval
        readLid = lid
    }

    var remaining: String? {
        guard let session else { return nil }
        guard let end = session.deadline else { return L10n.text("Awake.manual") }
        let interval = now().duration(to: end).components
        let seconds = max(0, Int(interval.seconds) + (interval.attoseconds > 0 ? 1 : 0))
        let amount = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        return L10n.format("Awake.remaining", amount)
    }

    var lidDescription: String {
        switch policy {
        case .sleepsOnClose: L10n.text("Awake.lid.sleeps")
        case .noSleepReported: L10n.text("Awake.lid.noSleep")
        case .unknown: L10n.text("Awake.lid.unknown")
        }
    }

    var failureText: String? {
        switch issue {
        case .invalidDuration: L10n.text("Awake.error.invalidDuration")
        case .busy: L10n.text("Awake.error.busy")
        case .denied: L10n.text("Awake.error.denied")
        case .notConfirmed: L10n.text("Awake.error.confirm")
        case .release: L10n.text("Awake.error.release")
        case .isolated: L10n.text("Awake.error.isolated")
        case nil: nil
        }
    }

    func validateDuration(_ valid: Bool) {
        guard !needsStop else { return }
        let previous = state
        if !valid { issue = .invalidDuration; message = nil }
        else if issue == .invalidDuration { issue = nil }
        if previous != state { onStateChange?() }
    }

    func start(_ mode: AwakeMode, minutes: Int) {
        guard !needsStop, !requestingDisplaySleep else { return }
        defer { onStateChange?() }
        message = nil
        displayError = false
        guard AwakeMode.durationRange.contains(minutes) else { issue = .invalidDuration; return }
        let seconds = minutes * 60
        let update = AwakeUpdateSession(mode: mode, deadline: seconds == 0 ? nil :
            updateNow() + UInt64(seconds) * 1_000_000_000)
        acquire(update, seconds: Double(seconds), end: seconds == 0 ? nil : now() + .seconds(seconds))
    }

    func snapshotForUpdate() throws -> AwakeUpdateSession? {
        guard !updateBusy else { throw AwakeFailure.busy }
        guard let session else { return nil }
        if let end = session.deadline, now() >= end {
            guard finish(.expired) else { throw AwakeFailure.release }
            return nil
        }
        guard running, power?.confirms(session.mode) == true else { throw AwakeFailure.notConfirmed }
        return session.update
    }

    func restoreAfterUpdate(_ update: AwakeUpdateSession) throws {
        guard !needsStop, !updateBusy else { throw AwakeFailure.busy }
        let start = now()
        let tick = updateNow()
        var end: ContinuousClock.Instant?
        var seconds: TimeInterval = 0
        if let deadline = update.deadline {
            guard deadline > tick else { return }
            let remaining = deadline - tick
            guard remaining <= UInt64(AwakeMode.durationRange.upperBound * 60) * 1_000_000_000
            else { throw AwakeFailure.invalidDuration }
            end = start + .nanoseconds(Int64(remaining))
            // IOPM requires at least one second. The controller still stops
            // at the original instant, including a fractional last second.
            seconds = max(1, Double(remaining) / 1_000_000_000)
        }
        defer { onStateChange?() }
        message = nil
        displayError = false
        acquire(update, seconds: seconds, end: end)
        if let issue { throw issue }
        if let end, now() >= end, !finish(.expired) { throw AwakeFailure.release }
    }

    private func acquire(_ update: AwakeUpdateSession, seconds: TimeInterval, end: ContinuousClock.Instant?) {
        guard let power else { issue = .isolated; return }
        do { try power.acquire(update.mode, seconds: seconds) }
        catch {
            issue = error as? AwakeFailure ?? .denied
            // A request may have been created even though the initial readback
            // failed. If rolling it back failed too, continue until release.
            if issue == .release {
                pendingEnd = .unconfirmed
                monitor(until: nil)
            }
            return
        }
        session = .init(update: update, deadline: end)
        issue = nil
        policy = readLid()
        monitor(until: end)
    }

    private func monitor(until end: ContinuousClock.Instant?) {
        generation &+= 1
        timer?.cancel()
        let current = generation, step = checkInterval
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let now = ContinuousClock.now
                let next = now.advanced(by: step)
                // Native timeout plus a monotonic deadline. A failed release
                // at a deadline must back off instead of polling continuously.
                let check = self?.pendingEnd == nil ? min(end ?? next, next) : next
                do { try await Task.sleep(until: check, clock: .continuous) }
                catch { return }
                guard let self, self.generation == current, !Task.isCancelled else { return }
                self.refresh()
                guard self.needsStop else { return }
            }
        }
    }

    func refresh() {
        if issue == .release { _ = stop(); return }
        policy = readLid()
        guard let session else { return }
        if let end = session.deadline, now() >= end {
            _ = finish(.expired)
        } else if power?.confirms(session.mode) != true {
            _ = finish(.unconfirmed)
        }
    }

    @discardableResult func stop() -> Bool { finish(.manual) }

    private func finish(_ requested: End) -> Bool {
        guard needsStop else { return true }
        let reason = pendingEnd ?? requested
        if displayTask?.isRunning == true { displayTask?.terminate() }
        do { try power?.release() }
        catch {
            let previous = state
            pendingEnd = reason
            issue = .release
            if previous != state { onStateChange?() }
            return false
        }
        generation &+= 1
        timer?.cancel()
        timer = nil
        session = nil
        pendingEnd = nil
        issue = reason == .unconfirmed ? .notConfirmed : nil
        displayError = false
        switch reason {
        case .manual: message = L10n.text("Awake.stopped")
        case .expired: message = L10n.text("Awake.expired")
        case .unconfirmed: message = nil
        }
        onStateChange?()
        return true
    }

    /// The user alone requests this one-shot action. An already accepted
    /// display-off command cannot be reversed by simulating user input.
    func turnOffDisplay() {
        guard !requestingDisplaySleep, running, session?.mode == .system,
              power is NativeAwakePower else { return }
        refresh()
        guard running else { return }
        let current = generation
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        requestingDisplaySleep = true
        displayTask = task
        displayError = false
        task.terminationHandler = { [weak self] process in
            let failed = process.terminationStatus != 0
            Task { @MainActor in
                guard let self, self.displayTask === process else { return }
                self.displayTimeout?.cancel()
                self.displayTimeout = nil
                self.displayTask = nil
                self.requestingDisplaySleep = false
                if self.generation == current { self.displayError = failed }
            }
        }
        do {
            try task.run()
            displayTimeout = Task { @MainActor [weak self, weak task] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let task, self?.displayTask === task, task.isRunning else { return }
                task.terminate()
            }
        } catch {
            displayTask = nil
            requestingDisplaySleep = false
            displayError = true
        }
    }
}
