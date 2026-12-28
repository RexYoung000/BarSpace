import BarSpaceCore
import BarSpaceSystem
import Foundation
import IOKit.pwr_mgt

/// Optional live assertions are scoped to the probe. It never turns the display off,
/// modifies the lid policy, or changes power preferences.
@main enum AwakeProbe {
    enum Failure: Error { case wrongArguments, unavailable, missing, residual, endedEarly, didNotExpire }

    /// Check the OS list independently from the driver's local token. Filter by
    /// our PID first so no unrelated assertion details are logged or compared.
    static func systemCount(_ mode: AwakeMode) throws -> Int {
        var table: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&table) == kIOReturnSuccess,
              let map = table?.takeRetainedValue() as NSDictionary? else { throw Failure.unavailable }
        let pid = NSNumber(value: ProcessInfo.processInfo.processIdentifier)
        guard let rows = map[pid] else { return 0 }
        guard let entries = rows as? [[String: Any]] else { throw Failure.unavailable }
        let kind = mode == .system ? kIOPMAssertionTypePreventUserIdleSystemSleep :
            kIOPMAssertionTypePreventUserIdleDisplaySleep
        return entries.filter {
            $0[kIOPMAssertionTypeKey] as? String == kind &&
            ($0[kIOPMAssertionNameKey] as? String)?.hasPrefix("BarSpace: ") == true &&
            ($0[kIOPMAssertionLevelKey] as? NSNumber)?.intValue == kIOPMAssertionLevelOn
        }.count
    }

    @MainActor static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.isEmpty || args == ["--assertions"] else { throw Failure.wrongArguments }
            print("Read-only lid report:", LidPolicy.read())
            guard !args.isEmpty else { return }
            for mode in AwakeMode.allCases {
                let power = NativeAwakePower()
                defer { try? power.release() }
                guard try systemCount(mode) == 0 else { throw Failure.residual }
                try power.acquire(mode, seconds: 5)
                guard power.confirms(mode), !power.confirms(mode == .display ? .system : .display),
                      try systemCount(mode) == 1 else { throw Failure.missing }
                print("PASS acquire", mode.rawValue, "OS count 1, lid report:", LidPolicy.read())
                try await Task.sleep(for: .milliseconds(400))
                guard try systemCount(mode) == 1 else { throw Failure.endedEarly }
                try power.release()
                guard !power.confirms(mode), try systemCount(mode) == 0 else { throw Failure.residual }
                print("PASS release", mode.rawValue, "OS count 0")
                let start = ContinuousClock.now
                try power.acquire(mode, seconds: 2)
                guard power.confirms(mode), try systemCount(mode) == 1 else { throw Failure.missing }
                var alive = 0
                while ContinuousClock.now - start < .seconds(5) {
                    try await Task.sleep(for: .milliseconds(100))
                    let present = try systemCount(mode)
                    if present == 0 { break }
                    guard present == 1 else { throw Failure.residual }
                    if ContinuousClock.now - start < .milliseconds(1700) { alive += 1 }
                }
                let elapsed = ContinuousClock.now - start
                guard alive > 0, elapsed >= .milliseconds(1750) else { throw Failure.endedEarly }
                guard !power.confirms(mode), try systemCount(mode) == 0 else { throw Failure.didNotExpire }
                try power.release()
                try power.release()
                print("PASS native timeout", mode.rawValue, "early live samples", alive, "OS count 0 at", elapsed)
            }
            print("Final lid report:", LidPolicy.read())
        } catch {
            print("FAIL", error)
            exit(1)
        }
    }
}
