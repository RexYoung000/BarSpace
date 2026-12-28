import Foundation

public struct CounterPair: Equatable, Sendable {
    public let a: UInt64
    public let b: UInt64
    public init(_ a: UInt64, _ b: UInt64) { self.a = a; self.b = b }
}

public struct TransferRate: Equatable, Sendable {
    public var a: Double
    public var b: Double
    public init(_ a: Double = 0, _ b: Double = 0) { self.a = a; self.b = b }
}

/// A counter that only bills a delta when the source exists in both consecutive samples.
/// Link churn, reset counters and calls separated by sleep never become huge rates.
public struct CounterSampler: Sendable {
    private var counters: [String: CounterPair] = [:]
    private var previous: TimeInterval?
    public private(set) var total = TransferRate()

    public init() {}
    /// Suspension loses the current rate but preserves the running total. Disabling
    /// a plugin ends its session, so neither the rate nor the total survives.
    public mutating func endSession() { self = CounterSampler() }

    public mutating func resetBaseline() {
        counters = [:]
        previous = nil
    }
    public mutating func update(_ current: [String: CounterPair], at now: TimeInterval) -> TransferRate? {
        guard now.isFinite else { resetBaseline(); return nil }
        defer { counters = current; previous = now }
        guard let previous, now > previous, now - previous < 6 else { return nil }
        let interval = now - previous
        var delta = TransferRate()
        var valid = current.isEmpty
        for (name, next) in current {
            guard let prior = counters[name], next.a >= prior.a, next.b >= prior.b else { continue }
            delta.a += Double(next.a - prior.a)
            delta.b += Double(next.b - prior.b)
            valid = true
        }
        if !valid { return nil }
        total.a += delta.a
        total.b += delta.b
        return TransferRate(delta.a / interval, delta.b / interval)
    }
}

public struct CPUSampler: Sendable {
    public struct Ticks: Sendable {
        public var user, system, idle, nice: UInt32
        public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
            self.user = user
            self.system = system
            self.idle = idle
            self.nice = nice
        }
    }
    public struct Load: Sendable {
        public let user, system, idle: Double
        public var used: Double { min(100, user + system) }
    }
    private var last: Ticks?
    public init() {}
    public mutating func update(_ ticks: Ticks) -> Load? {
        defer { last = ticks }
        guard let last else { return nil }
        let u = Double(ticks.user &- last.user) + Double(ticks.nice &- last.nice)
        let s = Double(ticks.system &- last.system)
        let i = Double(ticks.idle &- last.idle)
        let sum = u + s + i
        guard sum > 0 && sum < 100_000_000 else { return nil }
        return Load(user: 100 * u / sum, system: 100 * s / sum, idle: 100 * i / sum)
    }
}
