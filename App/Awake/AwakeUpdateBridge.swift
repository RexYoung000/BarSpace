import BarSpaceSystem
import Darwin
import Foundation

/// A private, inherited socket gives a fresh IOPM readback for each check.
/// Closing the socket on host exit leaves the independent assertion in place.
@MainActor final class AwakeUpdateBridge {
    private let process: Process
    private let channel: FileHandle
    private let deadline: UInt64
    private var cancelled = false

    private init(process: Process, channel: FileHandle, deadline: UInt64) {
        self.process = process
        self.channel = channel
        self.deadline = deadline
    }

    static func arguments(for session: AwakeUpdateSession?, until limit: UInt64, directory: URL) -> [String] {
        let awakeUntil = session.map { min($0.deadline ?? limit, limit) } ?? 0
        return ["--awake-update", session?.mode.rawValue ?? "none", String(awakeUntil),
                String(limit), directory.lastPathComponent]
    }

    static func start(_ session: AwakeUpdateSession?, directory: URL) throws -> AwakeUpdateBridge {
        guard let host = Bundle.main.bundleIdentifier, let executable = Bundle.main.executableURL,
              directory.isFileURL, UUID(uuidString: directory.lastPathComponent) != nil,
              directory.deletingLastPathComponent().standardizedFileURL.path ==
                FileManager.default.temporaryDirectory.appendingPathComponent(host + ".update-v1").standardizedFileURL.path
        else { throw AwakeFailure.denied }

        let deadline = AwakeUpdateSession.now + 180_000_000_000
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw AwakeFailure.denied }
        let channel = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        var enabled: Int32 = 1
        for fd in sockets {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw AwakeFailure.denied }
        }

        let process = Process()
        process.executableURL = executable.deletingLastPathComponent().appendingPathComponent("栏间网络统计")
        process.arguments = arguments(for: session, until: deadline, directory: directory)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = child
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let bridge = AwakeUpdateBridge(process: process, channel: channel, deadline: deadline)
        do {
            try process.run()
            try child.close()
            guard bridge.check(timeout: 1_500) else { throw AwakeFailure.notConfirmed }
            return bridge
        } catch {
            bridge.cancel()
            throw error
        }
    }

    func confirmed() -> Bool { check(timeout: 400) }

    private func check(timeout: Int32) -> Bool {
        guard !cancelled, process.isRunning, AwakeUpdateSession.now < deadline else { return false }
        let fd = channel.fileDescriptor
        var byte: UInt8 = 1
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard send(fd, &byte, 1, MSG_DONTWAIT) == 1,
              poll(&event, 1, timeout) == 1, event.revents == POLLIN,
              recv(fd, &byte, 1, MSG_DONTWAIT) == 1, byte == 2,
              process.isRunning, AwakeUpdateSession.now < deadline else {
            cancel()
            return false
        }
        return true
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        if process.isRunning { process.terminate() }
        try? channel.close()
    }
}
