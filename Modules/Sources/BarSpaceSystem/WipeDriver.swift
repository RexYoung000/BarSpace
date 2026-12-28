import Foundation
import BarSpaceCore
import ApplicationServices
import Carbon.HIToolbox

public struct WipePermissions: Equatable, Sendable {
    public let accessibility: Bool
    public let input: Bool
    public let secureInput: Bool

    public init(accessibility: Bool = false, input: Bool = false, secureInput: Bool = false) {
        self.accessibility = accessibility
        self.input = input
        self.secureInput = secureInput
    }
    public static func current() -> Self {
        Self(accessibility: AXIsProcessTrusted(), input: CGPreflightListenEventAccess(),
             secureInput: IsSecureEventInputEnabled())
    }
    public var ready: Bool { accessibility && input && !secureInput }
    public var explanation: String {
        if secureInput { return L10n.text("Core.wipe.secureInputHelp") }
        if !accessibility && !input { return L10n.text("Core.wipe.bothRequired") }
        if !accessibility { return L10n.text("Core.wipe.accessibilityRequired") }
        if !input { return L10n.text("Core.wipe.inputRequired") }
        return L10n.text("Core.wipe.ready")
    }
}

/// Only record the two transitions of Escape. All other events have exactly one
/// decision and their contents are neither inspected nor retained.
public enum WipeEventFilter {
    public static let required: CGEventMask = mask([
        .keyDown, .keyUp, .flagsChanged,
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .otherMouseDown,
        .otherMouseUp, .mouseMoved, .scrollWheel
    ]) | gestureMask
    // The local macOS probe returns gesture, magnify and swipe in the requested mask.
    // Reject a partial mask. It cannot establish real coverage of system-reserved gestures.
    public static let gestureMask: CGEventMask = (1 << 29) | (1 << 30) | (1 << 31)
    public static let requested: CGEventMask = {
        let optional: [UInt32] = [18, 19, 20, 23, 24, 32, 33, 34, 37, 38]
        return optional.reduce(required) { $0 | (CGEventMask(1) << $1) }
    }()
    static func mask(_ types: [CGEventType]) -> CGEventMask {
        types.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }
    }
    public static func complete(mask: CGEventMask) -> Bool { mask & required == required }

    /// Return true only when the event must be swallowed. Disabled taps are never re-armed.
    public static func consume(_ type: CGEventType, _ event: CGEvent, now: TimeInterval,
                               in session: inout WipeSession) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            session.end(.interrupted)
            return false
        }
        session.tick(now)
        guard session.active, type.rawValue < 64,
              (requested & (CGEventMask(1) << type.rawValue)) != 0 else { return false }
        if (type == .keyDown || type == .keyUp) && event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape {
            session.escape(down: type == .keyDown,
                           repeated: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, now: now)
        }
        return true
    }
}

/// One lifetime per attempt. Only a successfully presented cover can request
/// hiding. Cleanup may run from the UI or after the worker has released input.
/// A late frame can never hide the cursor after that attempt has ended.
public final class WipeCursor: @unchecked Sendable {
    private enum State { case ready, hidden, restored }
    private let lock = NSLock()
    private var state = State.ready
    private let apply: @Sendable (Bool) -> Void

    public init(apply: @escaping @Sendable (Bool) -> Void) { self.apply = apply }

    @MainActor public func coverDidAppear() {
        lock.withLock {
            guard state == .ready else { return }
            state = .hidden
            apply(true)
        }
    }

    public func restore() {
        lock.withLock {
            let wasHidden = state == .hidden
            state = .restored
            if wasHidden { apply(false) }
        }
    }

    fileprivate func filterReleased(stalled: Bool) {
        // The compositor's cover expires before the worker watchdog. On a
        // normal end, give the main actor the first chance to remove it.
        if stalled { restore() }
        else {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) { [self] in
                restore()
            }
        }
    }
}

/// Each run has its own short-lived thread and run loop. The main actor can only ask it to
/// stop and confirm that the overlay still responds. No UI code owns the event tap.
public final class WipeDriver: @unchecked Sendable {
    /// Diagnostic categories never include a key, location, application or device identifier.
    public enum Interruption: String, Sendable {
        case unresponsive, secureInput, permissionChanged, sourceMissing, sourceDisabled, incompleteMask
        case callbackTimeout, disabledBySystem

        public var explanation: String {
            switch self {
            case .unresponsive: L10n.text("Core.wipe.unresponsive")
            case .secureInput: L10n.text("Core.wipe.secureInput")
            case .permissionChanged: L10n.text("Core.wipe.permissionChanged")
            case .sourceMissing: L10n.text("Core.wipe.sourceMissing")
            case .sourceDisabled: L10n.text("Core.wipe.sourceDisabled")
            case .incompleteMask: L10n.text("Core.wipe.incompleteMask")
            case .callbackTimeout: L10n.text("Core.wipe.callbackTimeout")
            case .disabledBySystem: L10n.text("Core.wipe.disabledBySystem")
            }
        }
    }

    /// A black frame must expire before a stalled main actor loses its input filter.
    public static let overlayLifetime: TimeInterval = 0.75
    public static let responsivenessLimit: TimeInterval = 1.5

    public enum Update: Sendable {
        case progress(remaining: Int, pressedAt: TimeInterval?, visibleUntil: TimeInterval)
        case finished(WipeSession.Exit)
    }
    public typealias Handler = @MainActor @Sendable (Update) -> Void
    private let lock = NSLock()
    private var started = false
    private var stop: WipeSession.Exit?
    private var lastAck: TimeInterval = 0
    private var issue: Interruption?
    public var interruption: Interruption? { lock.withLock { issue } }
    private let duration: WipeDuration
    private let handler: Handler
    private let cursor: WipeCursor
    private enum Scope {
        case session
        #if DEBUG
        case checkingThisProcess
        #endif
    }
    private let scope: Scope

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// This initializer is side-effect free. The one call to start() belongs to the
    /// explicit duration button. Never call it from launch, preferences or restore paths.
    public init(_ duration: WipeDuration, cursor: WipeCursor, update: @escaping Handler) {
        self.duration = duration
        self.cursor = cursor
        handler = update
        scope = .session
    }

    #if DEBUG
    /// Verification has a separate initializer. It takes no external PID and the
    /// factory below has no fallback from a failed local tap to a session tap.
    public init(checkingThisProcess duration: WipeDuration, cursor: WipeCursor, update: @escaping Handler) {
        self.duration = duration
        self.cursor = cursor
        handler = update
        scope = .checkingThisProcess
    }
    #endif
    public func start() {
        let start = lock.withLock {
            if started || stop != nil { return false }
            started = true
            lastAck = Self.now
            return true
        }
        guard start else { return }
        Thread.detachNewThread { [self] in
            Thread.current.name = "BarSpace.Wipe"
            Thread.current.qualityOfService = .userInteractive
            let reason = autoreleasepool { run() }
            lock.withLock { stop = reason }
            cursor.filterReleased(stalled: interruption == .unresponsive)
            Task { @MainActor [handler] in handler(.finished(reason)) }
        }
    }

    public func end(_ reason: WipeSession.Exit) {
        lock.withLock { if stop == nil { stop = reason } }
    }
    private func requestedEnd() -> WipeSession.Exit? {
        lock.withLock {
            if let stop { return stop }
            if Self.now - lastAck > Self.responsivenessLimit {
                if issue == nil { issue = .unresponsive }
                return .interrupted
            }
            return nil
        }
    }
    private func publish(_ session: WipeSession, now: TimeInterval) {
        let deadline = min(session.deadline, now + Self.overlayLifetime)
        let update = Update.progress(remaining: session.remaining(now), pressedAt: session.pressedAt,
                                     visibleUntil: deadline)
        Task { @MainActor [weak self] in
            guard let self, self.requestedEnd() == nil, Self.now < deadline else { return }
            self.lock.withLock { self.lastAck = Self.now }
            self.handler(update)
        }
    }
    private func report(_ problem: Interruption) {
        lock.withLock { if issue == nil { issue = problem } }
    }

    private func run() -> WipeSession.Exit {
        let permission = WipePermissions.current()
        guard permission.ready else {
            report(permission.secureInput ? .secureInput : .permissionChanged)
            return .unavailable
        }
        if let stop = requestedEnd() { return stop }
        let state = FilterState(duration, now: Self.now)
        return withExtendedLifetime(state) {
            let context = Unmanaged.passUnretained(state).toOpaque()
            guard let port = createFilter(context) else { report(.sourceMissing); return .unavailable }
            defer {
                CGEvent.tapEnable(tap: port, enable: false)
                CFMachPortInvalidate(port)
            }
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
                report(.sourceMissing); return .unavailable
            }
            let loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .defaultMode)
            defer { CFRunLoopRemoveSource(loop, source, .defaultMode) }
            CGEvent.tapEnable(tap: port, enable: true)
            guard completeFilterExists() else { report(.incompleteMask); return .unavailable }
            guard CGEvent.tapIsEnabled(tap: port) else { report(.sourceDisabled); return .unavailable }
            if let stop = requestedEnd() { return stop }
            state.armed = true
            var lastFrame: TimeInterval = -.infinity
            var lastPress: TimeInterval?
            var lastProbe: TimeInterval = Self.now
            while state.session.active {
                let now = Self.now
                if let reason = requestedEnd() { state.session.end(reason); break }
                if !CFMachPortIsValid(port) { report(.sourceMissing); state.session.end(.interrupted); break }
                if !CGEvent.tapIsEnabled(tap: port) { report(.sourceDisabled); state.session.end(.interrupted); break }
                if IsSecureEventInputEnabled() { report(.secureInput); state.session.end(.interrupted); break }
                if now - lastProbe >= 1 {
                    lastProbe = now
                    if !completeFilterExists() { report(.incompleteMask); state.session.end(.interrupted); break }
                    let access = WipePermissions.current()
                    if !access.ready {
                        report(access.secureInput ? .secureInput : .permissionChanged)
                        state.session.end(.interrupted)
                        break
                    }
                }
                state.session.tick(now)
                guard state.session.active else { break }
                // Send both edges promptly. The display interpolates between them.
                if lastPress != state.session.pressedAt || now - lastFrame >= 0.13 {
                    lastPress = state.session.pressedAt
                    publish(state.session, now: now)
                    lastFrame = now
                }
                CFRunLoopRunInMode(.defaultMode, min(0.03, state.session.deadline - now), false)
            }
            state.armed = false
            if let problem = state.problem { report(problem) }
            return state.session.exit ?? .interrupted
        }
    }

    private func createFilter(_ context: UnsafeMutableRawPointer) -> CFMachPort? {
        switch scope {
        case .session:
            return CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: WipeEventFilter.requested, callback: filterCallback,
                userInfo: context)
        #if DEBUG
        case .checkingThisProcess:
            return CGEvent.tapCreateForPid(pid: getpid(), place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: WipeEventFilter.requested, callback: filterCallback,
                userInfo: context)
        #endif
        }
    }

    private func completeFilterExists() -> Bool {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, (1...4096).contains(count) else { return false }
        var list = Array(repeating: CGEventTapInformation(), count: Int(count) + 4)
        let maximum = UInt32(list.count)
        guard CGGetEventTapList(maximum, &list, &count) == .success else { return false }
        return list.prefix(Int(count)).contains { entry in
            guard entry.tappingProcess == getpid(), entry.enabled, entry.options == .defaultTap,
                  WipeEventFilter.complete(mask: entry.eventsOfInterest) else { return false }
            switch scope {
            case .session:
                return entry.processBeingTapped == 0 && entry.tapPoint == .cgSessionEventTap
            #if DEBUG
            case .checkingThisProcess:
                return entry.processBeingTapped == getpid()
            #endif
            }
        }
    }
}

/// Callback and timer run on the same private run loop. The state never crosses threads.
private final class FilterState {
    var session: WipeSession
    var armed = false
    var problem: WipeDriver.Interruption?
    init(_ duration: WipeDuration, now: TimeInterval) { session = WipeSession(duration, now: now) }
}
private func filterCallback(_: CGEventTapProxy, type: CGEventType, event: CGEvent,
                            context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let context else { return Unmanaged.passUnretained(event) }
    let receiver = Unmanaged<FilterState>.fromOpaque(context).takeUnretainedValue()
    guard receiver.armed else { return Unmanaged.passUnretained(event) }
    if type == .tapDisabledByTimeout { receiver.problem = .callbackTimeout }
    if type == .tapDisabledByUserInput { receiver.problem = .disabledBySystem }
    if WipeEventFilter.consume(type, event, now: ProcessInfo.processInfo.systemUptime, in: &receiver.session) { return nil }
    return Unmanaged.passUnretained(event)
}
