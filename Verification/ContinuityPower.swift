// Compiled only in the disposable BarSpaceSystem, shared by the app and UsageAgent.
// Record only tokens already owned by this NativeAwakePower, never enumerate the machine.
import Foundation
import IOKit.pwr_mgt

enum ContinuityPower {
    static let directory = URL(fileURLWithPath: __LAB_DIRECTORY__)
    static func sample(_ id: IOPMAssertionID, _ event: String) {
        let begin = DispatchTime.now().uptimeNanoseconds
        let properties = IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any]
        let end = DispatchTime.now().uptimeNanoseconds
        let level = properties?[kIOPMAssertionLevelKey] as? NSNumber
        write(["event": event, "token": id, "beginNS": begin, "endNS": end,
               "type": properties?[kIOPMAssertionTypeKey] as? String ?? "unknown",
               "on": level?.intValue == kIOPMAssertionLevelOn])
    }

    static func released(_ id: IOPMAssertionID, _ result: IOReturn, since begin: UInt64) {
        write(["event": "release", "token": id, "beginNS": begin,
               "endNS": DispatchTime.now().uptimeNanoseconds, "result": result])
    }

    private static func write(_ fields: [String: Any]) {
        var row = fields
        row["pid"] = getpid()
        row["process"] = ProcessInfo.processInfo.processName
        row["bundle"] = Bundle.main.bundleIdentifier ?? "unknown"
        row["build"] = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        let file = directory.appendingPathComponent("power-\(getpid()).jsonl")
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
            data.append(10)
            let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try output.write(contentsOf: data)
            try output.close()
        } catch { NSLog("BarSpace Lab could not record IOPM observation") }
    }
}
