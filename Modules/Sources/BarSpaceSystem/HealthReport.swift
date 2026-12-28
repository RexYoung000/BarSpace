import Foundation

/// Each instance controls a single local report. Cancellation before launch prevents
/// the spawn. After launch it interrupts only the process that this instance created.
final class HealthReport: @unchecked Sendable {
    private let guardLock = NSLock()
    private let process: Process
    private var cancelled = false
    private var launched = false
    private var finished = false

    init() {
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "SPPowerDataType", "-timeout", "8"]
    }

    #if DEBUG
    init(testProcess: Process) { process = testProcess }
    #endif

    func cancel() {
        guardLock.withLock {
            cancelled = true
            if launched && !finished && process.isRunning { process.terminate() }
        }
    }

    func inspect() async -> BatteryHealth? {
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return read()
        } onCancel: { self.cancel() }
    }

    private func read() -> BatteryHealth? {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        defer { try? pipe.fileHandleForReading.close() }
        do {
            let started = try guardLock.withLock {
                if cancelled || launched { return false }
                try process.run()
                launched = true
                return true
            }
            guard started else { return nil }
            // One slow report must not occupy a slot indefinitely.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12) { [weak self] in
                self?.cancel()
            }
            var bytes = Data()
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
                if bytes.count + chunk.count > 4_194_304 { cancel(); break }
                bytes.append(chunk)
            }
            process.waitUntilExit()
            let valid = guardLock.withLock { finished = true; return !cancelled && process.terminationStatus == 0 }
            guard valid, !bytes.isEmpty else { return nil }
            return BatteryHealth.decode(bytes)
        } catch {
            cancel()
            if guardLock.withLock({ launched }) { process.waitUntilExit() }
            guardLock.withLock { finished = true }
            return nil
        }
    }
}

/// The host can also stop this child synchronously during application teardown,
/// without waiting for an actor hop that may never run after termination starts.
final class HealthReportSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var running: HealthReport?
    private var closed = false

    func start() -> HealthReport? {
        lock.withLock {
            guard !closed && running == nil else { return nil }
            let job = HealthReport()
            running = job
            return job
        }
    }
    func release(_ job: HealthReport) {
        lock.withLock { if running === job { running = nil } }
    }
    func shutdown() {
        let pending = lock.withLock { closed = true; return running }
        pending?.cancel()
    }
}
