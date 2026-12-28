import Foundation
import BarSpaceCore
import BarSpaceBridge
import IOKit.ps

public struct NativeChargeBackend: ChargeBackend {
    public init() {}

    public func read() -> ChargeLimitState {
        let data = BSReadNativeLimit()
        return ChargeLimitState(
            value: (data["limit"] as? NSNumber)?.intValue,
            supported: (data["choices"] as? [NSNumber] ?? []).map(\.intValue),
            error: (data["error"] as? String).map(Self.errorMessage))
    }

    public func apply(_ value: Int) throws {
        if let code = BSSetNativeLimit(value) { throw ChargeError.rejected(Self.errorMessage(code)) }
    }

    private static func errorMessage(_ code: String) -> String {
        switch code {
        case "serviceUnavailable": L10n.text("Core.nativeCharge.serviceUnavailable")
        case "readFailed": L10n.text("Core.nativeCharge.readFailed")
        case "statusFailed": L10n.text("Core.nativeCharge.statusFailed")
        case "invalidLimit": L10n.text("Core.nativeCharge.invalidLimit")
        case "settingsOnly": L10n.text("Core.nativeCharge.settingsOnly")
        case "accessFailed": L10n.text("Core.nativeCharge.accessFailed")
        case "choiceUnavailable": L10n.text("Core.nativeCharge.choiceUnavailable")
        case "rejected": L10n.text("Core.nativeCharge.rejected")
        case "interrupted": L10n.text("Core.nativeCharge.interrupted")
        default: L10n.text("Core.charge.unavailable")
        }
    }
}

/// Separate the system report from the frequent sensor path. It is large and can contain
/// identifying information. Retain only the health reading and discard all output on failure.
public struct BatteryHealth: Equatable, Sendable {
    public let capacity: Int?
    public let condition: String?
    public init(capacity: Int? = nil, condition: String? = nil) {
        self.capacity = capacity
        self.condition = condition
    }

    public static func decode(_ data: Data) -> Self? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["SPPowerDataType"] as? [[String: Any]],
              let health = entries.compactMap({ $0["sppower_battery_health_info"] as? [String: Any] }).first
        else { return nil }
        let reported = health["sppower_battery_health_maximum_capacity"]
        let raw = (reported as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: " %％"))
        let number = raw.flatMap(Int.init) ?? (reported as? NSNumber)?.intValue
        let valid = number.flatMap { (1...100).contains($0) ? $0 : nil }
        let condition: String? = switch (health["sppower_battery_health"] as? String)?.lowercased() {
        case "good", "normal", "sppower_battery_health_good", "正常": L10n.text("Core.health.normal")
        case "poor", "service recommended", "建议维修", "check battery": L10n.text("Core.health.service")
        default: nil
        }
        return BatteryHealth(capacity: valid, condition: condition)
    }


}

/// Read only the numeric fields we use. Never persist a name, serial or the raw dictionary.
struct AdapterReport {
    let watts: Int?
    let contract: AdapterContract?

    static func current() -> Self? {
        guard let fields = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        else { return nil }
        return Self(fields)
    }

    init(_ fields: [String: Any]) {
        func integer(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let n = Int(exactly: number) else { return nil }
            return n
        }
        watts = integer(fields[kIOPSPowerAdapterWattsKey]).flatMap { (1...500).contains($0) ? $0 : nil }
        // Watts alone describes the adapter. Only call this a negotiated ceiling when
        // the active index and actual V/A agree with one reported fixed profile.
        guard let index = integer(fields["UsbHvcHvcIndex"]), index >= 0,
              let menu = fields["UsbHvcMenu"] as? [[String: Any]], menu.count <= 64,
              let voltage = integer(fields["AdapterVoltage"]),
              let current = integer(fields[kIOPSPowerAdapterCurrentKey]) else {
            contract = nil
            return
        }
        let selected = menu.filter { integer($0["Index"]) == index }
        guard selected.count == 1, integer(selected[0]["MaxVoltage"]) == voltage,
              integer(selected[0]["MaxCurrent"]) == current,
              let profile = AdapterContract(millivolts: voltage, milliamps: current),
              watts.map({ profile.watts <= Double($0) + 1 }) ?? true else {
            contract = nil
            return
        }
        contract = profile
    }
}

/// Capture these gauges in the same sampling pass. Registry snapshots can trail
/// a change of power profile for tens of seconds on the target machine.
struct LivePower {
    var input: Double?
    var load: Double?
    var battery: Double?
    var fromCurrent: Double?

    static func read(_ sensors: BSReadOnlySensors?) -> Self {
        guard let sensors else { return Self() }
        let input = sensors.adapterInput(), load = sensors.systemLoad()
        let direct = sensors.signedBatteryWatts()
        return Self(input: input, load: load, battery: direct,
                    fromCurrent: corroboratingCurrent(direct, read: sensors.batteryCurrentWatts))
    }

    // Voltage and current are only used as a fallback or to confirm a net draw.
    static func corroboratingCurrent(_ direct: Double, read: () -> Double) -> Double? {
        if direct.isFinite && abs(direct) < 300 && direct > -0.05 { return nil }
        return read()
    }
}

public struct PowerFlow: Equatable, Sendable {
    public var watts: Double?
    public var drawingWhileConnected: Bool
    public let confirmedLoadDeficit: Bool
    public init(connected: Bool, charging: Bool, signedWatts: Double?, batteryMagnitude: Double?,
                input: Double?, load: Double? = nil, currentWatts: Double? = nil) {
        self.init(connected: connected, charging: charging, signedWatts: signedWatts,
                  readMagnitude: { batteryMagnitude }, input: input, load: load, currentWatts: currentWatts)
    }

    init(connected: Bool, charging: Bool, signedWatts: Double?, readMagnitude: () -> Double?,
         input: Double?, load: Double? = nil, currentWatts: Double? = nil) {
        // A positive IsCharging flag can coexist with a net draw from the battery.
        // Retain signed readings. Use a second indication to override the supply flag,
        // not a sign inferred from an unsigned sensor or from input minus load alone.
        let signed = signedWatts.flatMap { $0.isFinite && abs($0) < 300 ? $0 : nil }
        if connected, let load, let input, let signed, signed <= -0.05, load - input >= 0.1 {
            confirmedLoadDeficit = abs(load - input + signed) <= max(1, abs(signed) * 0.3)
        } else { confirmedLoadDeficit = false }
        // Validate all signed sources (including registry V × A) before deciding
        // whether the unsigned fallback or low-input corroboration is needed.
        let needsMagnitude = signed == nil ||
            (connected && !charging && (signed ?? 0) <= -0.05 && (input ?? .infinity) < 1)
        let batteryMagnitude = needsMagnitude ? readMagnitude() : nil
        let negativeCurrent = currentWatts.map { $0 <= -0.05 && $0 > -300 } ?? false
        let lowInput = !charging && (input ?? .infinity) < 1 && (batteryMagnitude ?? 0) > 2
        drawingWhileConnected = connected && (signed ?? 0) <= -0.05 && (confirmedLoadDeficit || negativeCurrent || lowInput)
        if let signed {
            // A stale positive sample immediately after unplugging is not a discharge.
            watts = connected || signed <= 0 ? signed : nil
        } else if !connected, let batteryMagnitude, batteryMagnitude > 1 && batteryMagnitude < 300 {
            watts = -batteryMagnitude
        } else if connected && !charging && batteryMagnitude == 0 {
            watts = 0
        } else { watts = nil }
    }
}

extension Readings {
    mutating func fillBattery(_ data: [String: NSNumber], sensors: BSReadOnlySensors?,
                              limit: ChargeLimitState, health: BatteryHealth?, adapter: @autoclosure () -> AdapterReport?,
                              live: LivePower = .init()) {
        var info = BatteryInfo()
        info.present = true
        info.plugged = data["external"]?.boolValue ?? data["plug"]?.boolValue
        info.charge = limit
        let chargingFlag = data["charging"]?.boolValue
        let charging = chargingFlag == true
        let full = data["full"]?.boolValue == true
        if let n = data["level"]?.doubleValue, (0...100).contains(n) { self[.level] = n }
        if let cycles = data["cycles"]?.doubleValue, cycles >= 0 { self[.cycles] = cycles }
        if let ratio = health?.capacity { self[.health] = Double(ratio) }
        info.healthDescription = health?.condition

        let telemetry = data["BatteryPower"].map { $0.doubleValue / 1_000 }.flatMap { abs($0) < 300 ? $0 : nil }
        let calculated: Double? = if let ma = data["ma"], let mv = data["mv"], (1...60_000).contains(mv.intValue) {
            ma.doubleValue * mv.doubleValue / 1_000_000
        } else { nil }
        let input = live.input.flatMap { (0...500).contains($0) ? $0 : nil }
        let load = live.load.flatMap { $0 > 0 && $0 <= 500 ? $0 : nil }
        let direct = live.battery.flatMap { abs($0) < 300 ? $0 : nil }
        let current = live.fromCurrent.flatMap { abs($0) < 300 ? $0 : nil }
        let gauge = direct ?? current
        let recordedInput = data["SystemPowerIn"].map { $0.doubleValue / 1_000 }.flatMap { (0...500).contains($0) ? $0 : nil }
        let recordedLoad = data["SystemLoad"].map { $0.doubleValue / 1_000 }.flatMap { (0...500).contains($0) ? $0 : nil }
        if info.plugged == true {
            let adapter = adapter()
            info.inputWatts = input ?? recordedInput
            info.adapterWatts = adapter?.watts
            info.contract = adapter?.contract
        }
        info.loadWatts = load ?? recordedLoad
        if let connected = info.plugged {
            let signed = gauge ?? telemetry ?? calculated
            // A power deficit is supporting evidence only within the same data source.
            let flow = PowerFlow(connected: connected, charging: charging, signedWatts: signed,
                                 readMagnitude: { sensors?.batteryPower().magnitude },
                                 input: gauge != nil ? input : recordedInput,
                                 load: gauge != nil ? load : recordedLoad,
                                 currentWatts: gauge != nil ? (direct == nil ? nil : current) : (telemetry == nil ? nil : calculated))
            self[.watts] = flow.watts
            // A registry deficit can describe only a fully registry-backed display.
            info.confirmedLoadDeficit = flow.confirmedLoadDeficit &&
                (gauge != nil || (telemetry != nil && input == nil && load == nil))
            if !connected || flow.drawingWhileConnected || chargingFlag != nil {
                info.state = Supply.classify(connected: connected, charging: charging, full: full,
                                             level: self[.level], limit: limit.value,
                                             drawingWhileConnected: flow.drawingWhileConnected)
                if connected && !flow.drawingWhileConnected, let watts = flow.watts,
                   watts <= -0.05 || (!charging && watts >= 0.05) {
                    info.state = .unknown
                }
                if info.state == .charging && flow.watts == nil { info.state = .reportedCharging }
            }
            info.runtimeMinutes = BatteryInfo.remainingRuntime(data["runtime"]?.intValue, connected: connected,
                                                                charging: data["charging"]?.boolValue)
            if info.state == .charging {
                info.minutesToFull = BatteryInfo.validDuration(data["toFull"]?.intValue)
            }
        }
        if let temp = sensors?.batteryTemperature(), (1...95).contains(temp) { self[.batteryTemperature] = temp }
        else if let temp = data["temperature"]?.doubleValue, (100...9500).contains(temp) { self[.batteryTemperature] = temp / 100 }
        battery = info
    }
}
