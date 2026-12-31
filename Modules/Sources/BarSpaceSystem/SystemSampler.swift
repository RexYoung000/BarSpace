import Foundation
import BarSpaceCore
import BarSpaceBridge

/// Actor isolation keeps IOKit, Mach and filesystem calls off AppKit's event loop.
public actor SystemSampler {
    private var processor = CPUSampler()
    private var disk = CounterSampler()
    private var network = CounterSampler()
    private var sensors: BSReadOnlySensors?
    private var interfaces = Set<String>()
    private var linkIndices = [String: NSNumber]()
    private var interfaceStamp: TimeInterval?
    private var networkStarted: Date?
    private var sampledAt: TimeInterval?
    private var temperatures = TemperatureSampler()
    private var volume: (capacity: Double, free: Double, time: TimeInterval)?
    private var current = Set<PluginID>()
    private var menuCharge = MenuChargeTrend()
    private var charge = ChargeLimitState()
    private var chargeStamp: TimeInterval?
    private var health: BatteryHealth?
    private var healthStamp: TimeInterval?
    private var healthTask: Task<BatteryHealth?, Never>?
    private nonisolated let reportSlot = HealthReportSlot()
    public init() {}

    deinit { healthTask?.cancel(); reportSlot.shutdown() }

    public nonisolated func stopReports() { reportSlot.shutdown() }

    /// A recorded stop must reach the actor even when the next sampling task is
    /// replaced before it gets to run. Keep the other plugins' cumulative counters.
    public func deactivate(_ ids: Set<PluginID>) {
        switchTo(current.subtracting(ids))
    }

    public func suspend() {
        invalidate()
        if let healthTask {
            healthTask.cancel()
            healthStamp = nil
        }
    }

    public func invalidate() {
        menuCharge = MenuChargeTrend()
        sampledAt = nil
        interfaceStamp = nil
        linkIndices.removeAll()
        chargeStamp = nil
        temperatures = TemperatureSampler()
        volume = nil
        sensors = nil
        disk.resetBaseline()
        network.resetBaseline()
        processor = CPUSampler()
    }

    public func refreshLimit() { chargeStamp = nil }

    public func commitLimit(_ value: Int, expected: Int) throws -> ChargeLimitState {
        defer { chargeStamp = nil }
        guard current.contains(.battery) else { throw ChargeError.unavailable }
        charge = try ChargeTransaction.commit(value, expected: expected, via: NativeChargeBackend())
        return charge
    }

    private func switchTo(_ enabled: Set<PluginID>) {
        guard current != enabled else { return }
        current = enabled
        if !enabled.contains(.cpu) { processor = CPUSampler(); temperatures = TemperatureSampler() }
        if !enabled.contains(.disk) { volume = nil; disk.endSession() }
        if !enabled.contains(.network) {
            interfaces = []; interfaceStamp = nil; linkIndices.removeAll()
            network.endSession(); networkStarted = nil
        }
        if !enabled.contains(.battery) {
            menuCharge = MenuChargeTrend()
            charge = ChargeLimitState()
            chargeStamp = nil
            // Retain the job until its process has actually exited. Re-enabling
            // the plugin in this interval must not overlap two system reports.
            healthTask?.cancel()
            healthStamp = nil
            health = nil
        }
        if !enabled.contains(.cpu) && !enabled.contains(.battery) { sensors = nil }
    }

    public func sample(_ enabled: Set<PluginID>) -> Readings {
        let date = Date()
        let now = ProcessInfo.processInfo.systemUptime
        if let sampledAt, now - sampledAt >= 6 { invalidate() }
        switchTo(enabled)
        sampledAt = now
        var result = Readings()
        result.updatedAt = date
        if sensors == nil && (!enabled.isDisjoint(with: [.battery, .cpu])) { sensors = BSReadOnlySensors() }

        if enabled.contains(.cpu) { readCPU(&result) }
        if enabled.contains(.memory) { readMemory(&result) }
        if enabled.contains(.disk) { readDisk(&result, now: now) }
        if enabled.contains(.network) { readNetwork(&result, now: now, date: date) }
        if enabled.contains(.battery) {
            result.batteryTemperatureSampledAt = ProcessInfo.processInfo.systemUptime
            readBattery(&result, now: now)
        }
        return result
    }

    private func readCPU(_ result: inout Readings) {
        let t = BSHostTicks()
        if t.valid {
            if let load = processor.update(.init(user: t.user, system: t.system, idle: t.idle, nice: t.nice)) {
                result[.cpuLoad] = load.used
                result[.cpuUser] = load.user
                result[.cpuSystem] = load.system
                result[.cpuIdle] = load.idle
            }
        } else {
            processor = CPUSampler()
            result.unavailable[.cpu] = L10n.text("Core.sampler.cpu")
        }
        result.thermalPressure = ThermalPressure(ProcessInfo.processInfo.thermalState)
        let sensors = sensors
        temperatures.apply(to: &result, at: ProcessInfo.processInfo.systemUptime) {
            let mean = sensors?.processorTemperature()
            return .init(mean: mean, peak: sensors?.cpuPeakTemperature, count: sensors?.cpuSensorCount ?? 0,
                         airport: sensors?.airportTemperature())
        }
    }

    private func readMemory(_ result: inout Readings) {
        let memory = BSHostMemory()
        guard memory.valid, memory.capacity > 0 else {
            result.unavailable[.memory] = L10n.text("Core.sampler.memory")
            return
        }
        let total = Double(memory.capacity)
        let used = Double(memory.used)
        result.memoryCapacity = total
        result[.memoryUsed] = used
        result[.memoryFree] = total - used
        result[.memoryLoad] = used / total * 100
        result[.memoryRemaining] = (total - used) / total * 100
        if let pressure = MemoryPressure(rawValue: Int(memory.pressure)) { result[.memoryPressure] = Double(pressure.rawValue) }
        if memory.validSwap { result[.swap] = Double(memory.swapped) }
    }

    private func readDisk(_ result: inout Readings, now: TimeInterval) {
        if now - (volume?.time ?? -.infinity) >= 15 {
            let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
            let data = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
            let values = (try? data.resourceValues(forKeys: keys))
                ?? (try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys))
            if let capacity = values?.volumeTotalCapacity, let free = values?.volumeAvailableCapacity,
               capacity > 0, (0...capacity).contains(free) {
                volume = (Double(capacity), Double(free), now)
            } else { volume = nil }
        }
        if let volume {
            result.diskCapacity = volume.capacity
            result[.diskFree] = volume.free
            result[.diskUsed] = volume.capacity - volume.free
            result[.diskRemaining] = volume.free * 100 / volume.capacity
            result[.diskLoad] = (volume.capacity - volume.free) * 100 / volume.capacity
        } else {
            result.unavailable[.disk] = L10n.text("Core.sampler.diskSpace")
        }
        if let counters = BSDriveBytes() {
            let sample = disk.update(Self.convert(counters), at: now)
            result[.diskRead] = sample?.a
            result[.diskWrite] = sample?.b
        } else {
            disk.resetBaseline()
            result.unavailable[.disk] = L10n.text("Core.sampler.diskIO")
        }
    }

    /// Read just the link table during display sleep, leaving all real-time
    /// counters and other plugins suspended.
    public func networkOnly() -> NetworkSample {
        networkFrame(includeNames: false).sample
    }

    private func networkFrame(includeNames: Bool) -> (sample: NetworkSample, names: [String]) {
        let fields = BSNetworkBytes(linkIndices) ?? [:]
        let date = Date(), now = ProcessInfo.processInfo.systemUptime
        let continuous = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
        let indices = fields.compactMapValues { $0.count == 3 ? $0[2] : nil }
        if indices != linkIndices || now - (interfaceStamp ?? -.infinity) >= 30 {
            interfaces = Set(BSPhysicalInterfaces())
            linkIndices = indices
            interfaceStamp = now
        }
        return Self.carriers(fields, physical: interfaces, date: date, uptime: now,
                             continuousTime: continuous, includeNames: includeNames)
    }

    /// Require both a leaf Ethernet/Wi-Fi device and its numbered BSD link.
    /// A bridge contributes through its members only. Never deduplicate by bytes.
    static func carriers(_ fields: [String: [NSNumber]], physical: Set<String>, date: Date,
                         uptime: TimeInterval, continuousTime: TimeInterval? = nil) -> (sample: NetworkSample, names: [String]) {
        carriers(fields, physical: physical, date: date, uptime: uptime, continuousTime: continuousTime, includeNames: true)
    }

    static func carriers(_ fields: [String: [NSNumber]], physical: Set<String>, date: Date,
                         uptime: TimeInterval, continuousTime: TimeInterval?, includeNames: Bool)
        -> (sample: NetworkSample, names: [String]) {
        var counters = [String: CounterPair](), names = [String]()
        for (name, values) in fields {
            guard physical.contains(name), name.hasPrefix("en"), name.utf8.count > 2,
                  name.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
                  values.count == 3 else { continue }
            let index = values[2].uint32Value
            guard index > 0 else { continue }
            if includeNames { names.append(name) }
            counters["\(name)#\(index)"] = CounterPair(values[0].uint64Value, values[1].uint64Value)
        }
        if names.count > 1 { names.sort() }
        return (NetworkSample(date: date, uptime: uptime, counters: counters, continuousTime: continuousTime), names)
    }

    private func readNetwork(_ result: inout Readings, now: TimeInterval, date: Date) {
        let frame = networkFrame(includeNames: true)
        result.networkSample = frame.sample
        guard !frame.names.isEmpty else {
            network.resetBaseline()
            result.unavailable[.network] = L10n.text("Core.sampler.network")
            return
        }
        result.interfaces = frame.names
        if networkStarted == nil { networkStarted = date }
        result.networkStartedAt = networkStarted
        let sample = network.update(frame.sample.counters, at: now)
        result[.upload] = sample?.a
        result[.download] = sample?.b
        result[.uploaded] = network.total.a
        result[.downloaded] = network.total.b
    }

    private func readBattery(_ result: inout Readings, now: TimeInterval) {
        guard let data = BSBatterySample(), data["level"] != nil else {
            menuCharge = MenuChargeTrend()
            result.battery.state = .noBattery
            result.unavailable[.battery] = L10n.text("Core.sampler.battery")
            return
        }
        if now - (chargeStamp ?? -.infinity) >= 15 {
            charge = NativeChargeBackend().read()
            chargeStamp = now
        }
        if healthTask == nil, now - (healthStamp ?? -.infinity) >= (health == nil ? 300 : 21_600),
           let report = reportSlot.start() {
            healthStamp = now
            let task = Task.detached(priority: .utility) { [reportSlot] in
                defer { reportSlot.release(report) }
                return await report.inspect()
            }
            healthTask = task
            Task { [weak self] in
                let value = await task.value
                await self?.acceptHealth(value)
            }
        }
        result.fillBattery(data, sensors: sensors, limit: charge, health: health,
                           adapter: AdapterReport.current(), live: LivePower.read(sensors))
        menuCharge.apply(to: &result, charging: data["charging"]?.boolValue, at: now)
    }

    private func acceptHealth(_ value: BatteryHealth?) {
        defer { healthTask = nil }
        guard healthTask?.isCancelled == false, current.contains(.battery) else { return }
        health = value
    }

    private static func convert(_ samples: [String: [NSNumber]]) -> [String: CounterPair] {
        samples.compactMapValues { numbers in
            guard numbers.count == 2 else { return nil }
            return CounterPair(numbers[0].uint64Value, numbers[1].uint64Value)
        }
    }
}

extension ThermalPressure {
    init?(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: return nil
        }
    }
}

/// One CPU/AirPort pass per polling interval. Only real CPU passes contribute to the window.
struct TemperatureSampler {
    struct Pass {
        let mean: Double?
        let peak: Double?
        let count: Int
        let airport: Double?
    }

    private var lastTick: TimeInterval?
    private var sampledAt: TimeInterval?
    private var pass: Pass?
    private var label: String?
    private var startedAt: TimeInterval?
    private var points: [(time: TimeInterval, mean: Double)] = []

    mutating func apply(to result: inout Readings, at now: TimeInterval, poll: () -> Pass) {
        guard now.isFinite else { self = Self(); return }
        if let lastTick, now < lastTick || now - lastTick >= 6 { self = Self() }
        lastTick = now
        // Age the window on the publication clock, including cached frames.
        if let first = points.first, now - first.time > 30 {
            points.removeAll { now - $0.time > 30 }
            if points.isEmpty { startedAt = nil }
        }
        if now - (sampledAt ?? -.infinity) >= 3 {
            let next = poll()
            sampledAt = now
            pass = next
            label = if next.count == 1 {
                L10n.format("Core.sampler.sensor", next.count)
            } else if next.count > 0 {
                L10n.format("Core.sampler.sensors", next.count)
            } else { nil }
            if let mean = next.mean, mean.isFinite, next.count > 0 {
                if startedAt == nil { startedAt = now }
                points.append((now, mean))
            }
        }
        guard let pass, let sampledAt else { return }
        result.cpuTemperatureSampledAt = sampledAt
        result.airportTemperature = pass.airport.flatMap { $0.isFinite ? $0 : nil }
        result[.cpuTemperature] = pass.count > 0 ? pass.mean : nil
        result.cpuPeakTemperature = pass.count > 0 ? pass.peak.flatMap { $0.isFinite ? $0 : nil } : nil
        result.cpuMean30Temperature = points.isEmpty ? nil : points.reduce(0) { $0 + $1.mean } / Double(points.count)
        result.cpuMean30SampleCount = points.count
        result.cpuMean30ObservedSeconds = startedAt.map { min(30, now - $0) } ?? 0
        result.cpuSensorLabel = label
    }
}
