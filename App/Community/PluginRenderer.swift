import Foundation
import Security

@MainActor enum PluginRenderer {
    private final class BundleMarker {}
    private static let executable = Bundle(for: BundleMarker.self).executableURL?
        .deletingLastPathComponent().appendingPathComponent("BarSpacePluginRunner")

    // Refuse even a validly signed worker if it has access beyond the sandbox.
    nonisolated static func check(_ url: URL) throws {
        var code: SecStaticCode?
        var attributes: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, flags, &attributes) == errSecSuccess,
              let info = attributes as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == "app.barspace.mac.pluginrunner",
              let rights = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              rights.count == 1, rights["com.apple.security.app-sandbox"] as? Bool == true
        else { throw LocalPluginError.runner }
        if let group = Bundle.main.object(forInfoDictionaryKey: "BarSpaceGroup") as? String, !group.isEmpty {
            guard let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
                  group == team + ".app.barspace.shared" else { throw LocalPluginError.runner }
        }
    }

    static func waitForExit(_ process: Process, until deadline: ContinuousClock.Instant,
                            finished: AsyncStream<Void>) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in finished { break }
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw LocalPluginError.timeout
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline, !process.isRunning else { throw LocalPluginError.timeout }
    }

    static func render(_ plugin: LocalPlugin, at date: Date) async throws -> String {
        try Task.checkCancellation()
        try plugin.validate()
        guard let executable else { throw LocalPluginError.runner }
        try await Task.detached { try check(executable) }.value
        try Task.checkCancellation()
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = [String(Int64(date.timeIntervalSince1970 * 1000))]
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Register before launch. A fast worker may finish before the first await.
        let (finished, completion) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in completion.finish() }
        let deadline = ContinuousClock.now + .seconds(2)
        do { try process.run() } catch { throw LocalPluginError.runner }
        // The worker consumes stdin before evaluating anything. Only a bounded
        // single line ever comes back, even when a plugin throws an exception.
        defer {
            if process.isRunning { process.terminate() }
        }
        try input.fileHandleForWriting.write(contentsOf: Data(plugin.source.utf8))
        try input.fileHandleForWriting.close()
        try await waitForExit(process, until: deadline, finished: finished)
        guard process.terminationReason == .exit else { throw LocalPluginError.runner }
        switch process.terminationStatus {
        case 0: break
        case 2: throw LocalPluginError.script
        case 3: throw LocalPluginError.render
        case 4: throw LocalPluginError.output
        case 5: throw LocalPluginError.memory
        default: throw LocalPluginError.runner
        }
        guard let bytes = try output.fileHandleForReading.read(upToCount: 97), bytes.count <= 96,
              let line = String(data: bytes, encoding: .utf8), LocalPlugin.validLine(line, limit: 16)
        else { throw LocalPluginError.output }
        return line
    }
}
