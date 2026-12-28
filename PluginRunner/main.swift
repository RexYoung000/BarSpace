// One render per process. No JSExport, Objective-C objects or host APIs.
import Foundation
import JavaScriptCore

// Also bound the lifetime if the parent exits while a script is running.
alarm(4)
let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
watchdog.schedule(deadline: .now(), repeating: .milliseconds(20))
watchdog.setEventHandler { @Sendable in
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    if result != KERN_SUCCESS || info.resident_size > 96 * 1024 * 1024 { _exit(5) }
}
watchdog.resume()

guard CommandLine.arguments.count == 2, let now = Int64(CommandLine.arguments[1]),
      let source = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8),
      source.utf8.count <= 8192, let context = JSContext() else { exit(1) }
context.evaluateScript(source)
guard context.exception == nil else { exit(2) }
let value = context.evaluateScript("render(\(now))")
guard context.exception == nil else { exit(3) }
guard let value, value.isString, let text = value.toString(), text.utf8.count <= 96 else { exit(4) }
FileHandle.standardOutput.write(Data(text.utf8))
