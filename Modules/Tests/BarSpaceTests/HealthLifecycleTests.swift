import Foundation
import Testing
@testable import BarSpaceSystem

@Suite("低频健康度读取的生命周期")
struct HealthLifecycleTests {
    private func temporaryProcess() -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["6"]
        return p
    }
    #if DEBUG
    @Test func cancelInFlight() async throws {
        let process = temporaryProcess()
        let report = HealthReport(testProcess: process)
        let task = Task.detached(priority: .utility) { await report.inspect() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sawRunning = process.isRunning
        let cancellation = ContinuousClock.now
        task.cancel()
        let result = await task.value
        #expect(sawRunning)
        #expect(!process.isRunning)
        #expect(result == nil)
        #expect(ContinuousClock.now - cancellation < .seconds(2))
    }

    @Test func cancelledBeforeStart() async {
        let process = temporaryProcess()
        let report = HealthReport(testProcess: process)
        report.cancel()
        let result = await report.inspect()
        #expect(result == nil)
        #expect(!process.isRunning)
        #expect(process.processIdentifier == 0)
    }
    #endif

    @Test func healthSlotHasOnlyOneOwner() throws {
        let slot = HealthReportSlot()
        let first = try #require(slot.start())
        #expect(slot.start() == nil)
        slot.release(first)
        let second = try #require(slot.start())
        slot.release(first)
        #expect(slot.start() == nil)
        slot.shutdown()
        slot.release(second)
        #expect(slot.start() == nil)
    }
}
