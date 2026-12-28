import BarSpaceCore
import Foundation
import IOKit
import IOKit.pwr_mgt

/// The property reports policy now. It is not evidence of uninterrupted execution.
public enum LidPolicy: Equatable, Sendable {
    case sleepsOnClose, noSleepReported, unknown

    public static func read() -> Self {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return .unknown }
        defer { IOObjectRelease(root) }
        guard let flag = IORegistryEntryCreateCFProperty(root, kAppleClamshellCausesSleepKey as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
        else { return .unknown }
        return flag.boolValue ? .sleepsOnClose : .noSleepReported
    }
}

public enum AwakeFailure: Error, Equatable, Sendable {
    case invalidDuration, busy, denied, notConfirmed, release, isolated
}

/// Only an explicitly requested session holds an assertion. This API cannot modify
/// persistent pmset preferences, wake a display, generate input or bypass a lock.
@MainActor public protocol AwakePreventing: AnyObject {
    func acquire(_ mode: AwakeMode, seconds: TimeInterval) throws
    func confirms(_ mode: AwakeMode) -> Bool
    func release() throws
}

@MainActor public final class NativeAwakePower: AwakePreventing {
    private var token: IOPMAssertionID?
    public init() {}

    private func kind(_ mode: AwakeMode) -> String {
        mode == .display ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
    }

    public func acquire(_ mode: AwakeMode, seconds: TimeInterval) throws {
        guard token == nil else { throw AwakeFailure.busy }
        guard seconds.isFinite, (0...86_400).contains(seconds), seconds == 0 || seconds >= 1 else {
            throw AwakeFailure.invalidDuration
        }
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithDescription(kind(mode) as CFString,
            "BarSpace: \(mode.title)" as CFString, nil, nil, nil, seconds,
            seconds == 0 ? nil : kIOPMAssertionTimeoutActionRelease as CFString, &id)
        guard result == kIOReturnSuccess else { throw AwakeFailure.denied }
        token = id
        guard confirms(mode) else {
            try release()
            throw AwakeFailure.notConfirmed
        }
    }

    public func confirms(_ mode: AwakeMode) -> Bool {
        guard let token,
              let attributes = IOPMAssertionCopyProperties(token)?.takeRetainedValue() as? [String: Any],
              let level = attributes[kIOPMAssertionLevelKey] as? NSNumber else { return false }
        return level.intValue == kIOPMAssertionLevelOn && attributes[kIOPMAssertionTypeKey] as? String == kind(mode)
    }

    public func release() throws {
        guard let id = token else { return }
        let result = IOPMAssertionRelease(id)
        // A native TimeoutActionRelease can win the race with the app's timer.
        if result != kIOReturnSuccess && result != kIOReturnNotFound && result != kIOReturnBadArgument {
            throw AwakeFailure.release
        }
        if result != kIOReturnSuccess, IOPMAssertionCopyProperties(id)?.takeRetainedValue() != nil {
            throw AwakeFailure.release
        }
        token = nil
    }

    deinit {
        if let token { IOPMAssertionRelease(token) }
    }
}
