import Foundation
import Darwin
import BarSpaceCore
import BarSpaceSystem

/// The UI host pauses when displays sleep. Measure the same sampler separately,
/// without a graphical session or power assertions, and without collecting user data.
/// Output only availability counts and the verification process's own resource use.
enum SustainedReadings {
    enum Invalid: String, Error {
        case resource = "无法读取验证进程资源"
        case value = "采样值越界"
        case capacity = "容量分项不符"
        case counters = "累计值回退"
        case history = "历史超出窗口"
        case stopping = "停用后仍有读数"
        case empty = "有指标在整个观测期间均无有效读数"
    }

    private struct Resource {
        let cpu: Double
        let footprint: Double
        let uptime = ProcessInfo.processInfo.systemUptime
        init() throws {
            var times = timespec()
            var info = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0, clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &times) == 0 else { throw Invalid.resource }
            cpu = Double(times.tv_sec) + Double(times.tv_nsec) / 1e9
            footprint = Double(info.ri_phys_footprint) / 1_048_576
        }
    }

    private struct Window {
        let start: Resource
        var samples = 0, gaps = 0, longest = 0
        var counts = [Int](repeating: 0, count: 5)
        mutating func count(_ readings: Readings) throws {
            samples += 1
            let groups: [[Field]] = [[.cpuLoad], [.memoryUsed, .memoryFree], [.diskFree, .diskRead, .diskWrite],
                                     [.upload, .download, .uploaded, .downloaded], [.level]]
            for (index, fields) in groups.enumerated() {
                if fields.allSatisfy({ readings[$0] != nil }) { counts[index] += 1 }
            }
            for (key, value) in readings.values {
                guard value.isFinite, !key.isPercentage || (0...100).contains(value),
                      !key.usesByteUnits || value >= 0 else { throw Invalid.value }
            }
            if let free = readings[.memoryFree], let used = readings[.memoryUsed], let all = readings.memoryCapacity,
               abs(used + free - all) > 1 { throw Invalid.capacity }
            if let free = readings[.diskFree], let used = readings[.diskUsed], let all = readings.diskCapacity,
               abs(used + free - all) > 1 { throw Invalid.capacity }
        }

        func record(_ name: String) throws {
            let now = try Resource()
            let dt = now.uptime - start.uptime
            guard dt > 0, now.cpu >= start.cpu else { throw Invalid.resource }
            let total = counts.map(String.init).joined(separator: ",")
            let measures = String(format: "%.3f,%.4f,%.3f", locale: Locale(identifier: "en_US_POSIX"),
                                  dt, (now.cpu - start.cpu) * 100 / dt, now.footprint)
            emit("\(Int(Date().timeIntervalSince1970)),\(name),\(measures),\(samples),\(total),\(gaps),\(longest)")
        }
    }

    static func run(seconds: Int) async throws {
        emit("epoch,phase,window_s,cpu_one_core_pct,footprint_mib,samples,cpu_ok,memory_ok,disk_ok,network_ok,battery_ok,gaps,max_history")
        let sampler = SystemSampler()
        defer { sampler.stopReports() }
        let metrics = Set(PluginID.metrics)
        let idle = min(60, max(1, seconds / 10))
        let before = Window(start: try Resource())
        try await Task.sleep(for: .seconds(idle))
        try before.record("idle")
        var history = History()
        var tally = Window(start: try Resource())
        var valid = [Bool](repeating: false, count: 5)
        var totals: (Double, Double)?
        let start = ContinuousClock.now
        let limit = start + .seconds(seconds)
        var nextSummary = start + .seconds(60)
        var previous = start
        var samples = 0
        while .now < limit {
            try Task.checkCancellation()
            let mark = ContinuousClock.now
            if mark - previous >= .seconds(6) {
                tally.gaps += 1
                await sampler.invalidate()
                history = History()
            }
            previous = mark
            let value = await sampler.sample(metrics)
            let now = ProcessInfo.processInfo.systemUptime
            try tally.count(value)
            for i in valid.indices where tally.counts[i] > 0 { valid[i] = true }
            if let up = value[.uploaded], let down = value[.downloaded] {
                if let totals, up < totals.0 || down < totals.1 { throw Invalid.counters }
                totals = (up, down)
            }
            history.add(value, at: now, enabled: metrics)
            for key in History.tracked {
                let line = history[key]
                guard let first = line.first, let last = line.last, last.time == now,
                      last.time - first.time <= History.length else { throw Invalid.history }
                tally.longest = max(tally.longest, line.count)
            }
            samples += 1
            let wake = min(limit, ContinuousClock.now + .seconds(1))
            try await Task.sleep(until: wake, tolerance: .milliseconds(60), clock: .continuous)
            if ContinuousClock.now >= nextSummary || ContinuousClock.now >= limit {
                try tally.record("active")
                tally = Window(start: try Resource())
                nextSummary += .seconds(60)
            }
        }
        if tally.samples > 0 { try tally.record("active") }
        guard samples > 0, valid.allSatisfy({ $0 }) else { throw Invalid.empty }
        let off = await sampler.sample([])
        guard off.values.isEmpty, off.networkStartedAt == nil, off.interfaces.isEmpty,
              !off.battery.present, off.diskCapacity == nil, off.memoryCapacity == nil else { throw Invalid.stopping }
        let after = Window(start: try Resource())
        try await Task.sleep(for: .seconds(idle))
        try after.record("stopped")
    }

    private static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}
