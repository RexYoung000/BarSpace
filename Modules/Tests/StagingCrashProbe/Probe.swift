import Foundation
import Darwin
import BarSpaceTransfer

/// Only the SwiftPM test suite launches this executable. Link the same sanitizer
/// as the parent at startup instead of loading a nested XCTest bundle at runtime.
@main enum StagingCrashProbe {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 1, let id = UUID(uuidString: args[0]) else { Darwin._exit(64) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarSpaceInterrupted-\(id.uuidString)", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: root.path) else { Darwin._exit(73) }
        let store = try TransferStore(root: root)
        for output in [false, true] {
            let ticket = try store.begin(clipboardChange: 8)
            let parent = output ? ticket.staging.appendingPathComponent("Output", isDirectory: true) : ticket.staging
            if output { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false) }
            let path = parent.appendingPathComponent(output ? "聊天记录.zip" : UUID().uuidString)
            let fd = try ticket.openTrackedFile(path, output: output)
            let partial = Data("仅作异常中断验证".utf8)
            let n = partial.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard n == partial.count else { Darwin._exit(70) }
        }
        let moved = try store.begin(clipboardChange: 8)
        let part = try moved.stage(data: Data([80, 75, 3, 4]), name: "临时.zip")
        let output = moved.staging.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try moved.prepareMove(part.url)
        try FileManager.default.moveItem(at: part.url, to: output.appendingPathComponent("临时.zip"))
        Darwin._exit(77)
    }
}
