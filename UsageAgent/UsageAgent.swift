import AppKit
import BarSpaceCore
import BarSpaceSystem
import OSLog

/// A per-login-session worker. The same directory lock used by the host
/// serializes all writes. A handoff message contains no data or commands.
@main @MainActor
final class UsageAgent: NSObject {
    private let sampler = SystemSampler()
    private let store = PreferencesRepository.local
    private let log = Logger(subsystem: "app.barspace.mac", category: "UsageAgent")
    private var meter: NetworkUsage?
    private var paused = Set<Notification.Name>()
    private var sampling: Task<Void, Never>?
    private var yielding = false
    private var termination: DispatchSourceSignal?

    static func main() {
        let agent = UsageAgent()
        agent.start()
        withExtendedLifetime(agent) { RunLoop.main.run() }
    }

    private func start() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            self?.meter?.interrupt()
            if self?.meter?.problem == .save {
                self?.log.error("Could not save usage before termination")
                self?.meter?.flush()
            }
            exit(self?.meter?.problem == .save ? 1 : 0)
        }
        termination = source
        source.resume()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(power(_:)), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handoff(_:)), name: NetworkUsage.hostRequest,
            object: nil, suspensionBehavior: .deliverImmediately)
        acquire()
    }

    private var permitted: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return store.permitsBackground(active: session?[kCGSessionOnConsoleKey] as? Bool == true)
    }

    private func acquire() {
        guard meter == nil else { return }
        guard permitted else { retry(); return }
        let usage = NetworkUsage(directory: store.directory)
        if usage.problem == .busy {
            // Wait for the host to exit without polling counters or reading history.
            let directory = store.directory
            DispatchQueue.global(qos: .utility).async {
                let released = NetworkUsage.waitForWriterExit(in: directory)
                DispatchQueue.main.async {
                    if released { self.acquire() }
                    else { self.retry() }
                }
            }
            return
        }
        guard usage.problem == nil else {
            log.error("Usage history unavailable")
            retry()
            return
        }
        meter = usage
        sampleIfAwake()
    }

    private func retry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self.acquire() }
    }

    private func sampleIfAwake() {
        guard let meter, !yielding, paused.isEmpty else { return }
        sampling?.cancel()
        sampling = Task { [weak meter] in
            while !Task.isCancelled {
                guard permitted else {
                    meter?.interrupt()
                    try? await Task.sleep(for: .seconds(30))
                    continue
                }
                let frame = await sampler.networkOnly()
                guard !Task.isCancelled, meter != nil else { return }
                if permitted { meter?.record(frame) } else { meter?.interrupt() }
                if meter?.problem != nil { log.error("Usage data could not be saved") }
                try? await Task.sleep(for: .seconds(30), tolerance: .seconds(3))
            }
        }
    }

    @objc private func power(_ event: Notification) {
        switch event.name {
        case NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification:
            paused.insert(event.name)
            sampling?.cancel()
            meter?.interrupt()
        case NSWorkspace.didWakeNotification:
            paused.remove(NSWorkspace.willSleepNotification)
            sampleIfAwake()
        case NSWorkspace.sessionDidBecomeActiveNotification:
            paused.remove(NSWorkspace.sessionDidResignActiveNotification)
            sampleIfAwake()
        default: break
        }
    }

    @objc private func handoff(_ notification: Notification) {
        guard meter != nil, !yielding,
              !NSRunningApplication.runningApplications(withBundleIdentifier: "app.barspace.mac").isEmpty else { return }
        yielding = true
        sampling?.cancel()
        Task {
            if paused.isEmpty && permitted {
                let final = await sampler.networkOnly()
                if paused.isEmpty && permitted { meter?.record(final) }
            }
            meter?.interrupt()
            yielding = false
            if meter?.problem == .save {
                log.error("Cannot hand off unsaved usage")
                sampleIfAwake()
                return
            }
            meter = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.acquire() }
        }
    }
}
