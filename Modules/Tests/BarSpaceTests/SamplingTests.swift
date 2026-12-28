import Testing
import Foundation
import BarSpaceCore
@testable import BarSpaceSystem

@Suite("状态计数与真机读数")
struct SamplingTests {
    @Test func differential() {
        var counter = CounterSampler()
        #expect(counter.update(["en0": .init(10, 30)], at: 1) == nil)
        #expect(counter.update(["en0": .init(30, 60)], at: 3) == .init(10, 15))
        #expect(counter.update(["en0": .init(100, 160)], at: 500) == nil)
        #expect(counter.update(["en0": .init(1, 1), "en2": .init(200, 100)], at: 501) == nil)
        #expect(counter.update(["en2": .init(220, 160)], at: 502) == .init(20, 60))
        #expect(counter.update([:], at: 503) == .init())
        #expect(counter.total == .init(40, 90))
    }

    @Test func disablingAndSuspendingHaveDifferentEffectsOnTotals() {
        var counter = CounterSampler()
        _ = counter.update(["en0": .init(8, 21)], at: 1)
        _ = counter.update(["en0": .init(28, 51)], at: 2)
        #expect(counter.total == .init(20, 30))
        counter.resetBaseline()
        let firstAwake = counter.update(["en0": .init(1000, 5010)], at: 3)
        #expect(firstAwake == nil && counter.total == .init(20, 30))
        _ = counter.update(["en0": .init(1012, 5019)], at: 4)
        #expect(counter.total == .init(32, 39))
        counter.endSession()
        let afterRestart = counter.update(["en0": .init(2112, 9312)], at: 5)
        #expect(afterRestart == nil && counter.total == .init(0, 0))
        let second = counter.update(["en0": .init(2113, 9356)], at: 6)
        #expect(second == .init(1, 44) && counter.total == .init(1, 44))
    }

    @Test func cpu() throws {
        var meter = CPUSampler()
        #expect(meter.update(.init(user: 25, system: 10, idle: 35, nice: 0)) == nil)
        let next = meter.update(.init(user: 55, system: 30, idle: 84, nice: 1))
        let load = try #require(next)
        #expect(load.user == 31)
        #expect(load.system == 20)
        #expect(load.used == 51)
        #expect(load.idle == 49)
    }

    @Test func health() throws {
        let data = Data(#"{"SPPowerDataType":[{"sppower_battery_health_info":{"sppower_battery_health_maximum_capacity":"91%","sppower_battery_health":"Good"}}]}"#.utf8)
        let useEnglish = Bundle.preferredLocalizations(from: ["zh-Hans", "en"],
                                                      forPreferences: Locale.preferredLanguages).first == "en"
        #expect(BatteryHealth.decode(data) == .init(capacity: 91, condition: useEnglish ? "Normal" : "正常"))
        #expect(BatteryHealth.decode(Data()) == nil)
        #expect(BatteryInfo.validDuration(65535) == nil)
    }

    @Test func selectedPowerProfileRequiresAnExactMatch() throws {
        let low = ["Index": 1, "MaxVoltage": 9000, "MaxCurrent": 3000]
        let active = ["Index": 4, "MaxVoltage": 20000, "MaxCurrent": 3500]
        let high = ["Index": 5, "MaxVoltage": 28000, "MaxCurrent": 5000]
        let fields: [String: Any] = ["Watts": 140, "Current": 3500, "AdapterVoltage": 20000,
                                     "UsbHvcHvcIndex": 4, "UsbHvcMenu": [high, low, active]]
        let report = AdapterReport(fields)
        #expect(report.watts == 140)
        let activeContract = try #require(report.contract)
        #expect(activeContract.watts == 70)
        #expect(activeContract.profile == "20 V × 3.5 A")
        for key in ["Current", "AdapterVoltage", "UsbHvcHvcIndex", "UsbHvcMenu"] {
            var partial = fields
            partial[key] = nil
            #expect(AdapterReport(partial).contract == nil)
            #expect(AdapterReport(partial).watts == 140)
        }
        for (key, value): (String, Any) in [
            ("Current", 5000), ("Current", 3500.2), ("AdapterVoltage", 28000),
            ("UsbHvcHvcIndex", 2), ("UsbHvcMenu", [active, active]), ("Watts", 45)
        ] {
            var invalid = fields
            invalid[key] = value
            #expect(AdapterReport(invalid).contract == nil)
        }
        #expect(AdapterReport(["Watts": true]).watts == nil)
        #expect(AdapterReport(["Watts": 70]).contract == nil)
        #expect(AdapterContract(millivolts: Int.max, milliamps: 200) == nil)
        #expect(AdapterContract(millivolts: 15000, milliamps: 0) == nil)
    }

    @Test func chargingFlagDoesNotDiscardBatteryDrawUnderLoad() {
        var sample = Readings()
        var raw: [String: NSNumber] = ["level": 50, "plug": 1, "charging": 1, "toFull": 22,
            "BatteryPower": -13091, "SystemPowerIn": 66430, "SystemLoad": 79521,
            "ma": -1075, "mv": 11445]
        let adapter = AdapterReport(["Watts": 70, "Current": 3500, "AdapterVoltage": 20000,
                                     "UsbHvcHvcIndex": 4, "UsbHvcMenu": [["Index": 4, "MaxVoltage": 20000, "MaxCurrent": 3500]]])
        var history = History()
        for t in 0...60 {
            sample.fillBattery(raw, sensors: nil, limit: .init(value: 100), health: nil, adapter: adapter)
            history.add(sample, at: Double(t), enabled: [.battery])
        }
        #expect(History.hasLine(history[.watts]))
        #expect(history[.watts].allSatisfy { $0.value == -13.091 })
        #expect(sample.battery.contract?.watts == 70)
        #expect(sample.battery.inputWatts == 66.43 && sample.battery.loadWatts == 79.521)
        #expect(sample.battery.state == .drawingWhileConnected)
        #expect(sample.battery.minutesToFull == nil)
        #expect(sample.battery.explanation(watts: sample[.watts]) == L10n.text("Core.battery.supplementing"))
        raw["BatteryPower"] = 495
        raw["SystemLoad"] = 65935
        raw["ma"] = 411
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: adapter)
        #expect(sample[.watts] == 0.495 && sample.battery.state == .charging)
        #expect(sample.battery.minutesToFull == 22)
        raw["plug"] = 0
        raw["charging"] = 0
        raw["BatteryPower"] = -9200
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: adapter)
        #expect(sample.battery.contract == nil && sample.battery.adapterWatts == nil)
        #expect(sample.battery.inputWatts == nil && sample.battery.minutesToFull == nil)
        #expect(sample[.watts] == -9.2 && sample.battery.state == .onBattery)
    }

    @Test func noFabricatedDirectionFromAnAdapterOrMissingPower() {
        var data: [String: NSNumber] = ["plug": 1, "charging": 1, "SystemLoad": 79521, "SystemPowerIn": 66430]
        var reading = Readings()
        reading.fillBattery(data, sensors: nil, limit: .init(), health: nil, adapter: nil)
        #expect(reading[.watts] == nil)
        #expect(reading.battery.state == .reportedCharging)
        data["BatteryPower"] = -7900
        data["SystemLoad"] = nil
        reading.fillBattery(data, sensors: nil, limit: .init(), health: nil, adapter: nil)
        #expect(reading[.watts] == -7.9)
        #expect(reading.battery.state == .unknown)
        data["ma"] = -600
        data["mv"] = 12000
        reading.fillBattery(data, sensors: nil, limit: .init(), health: nil, adapter: nil)
        #expect(reading.battery.state == .drawingWhileConnected)
        data["BatteryPower"] = 999999
        data["SystemLoad"] = 74000
        reading.fillBattery(data, sensors: nil, limit: .init(), health: nil, adapter: nil)
        #expect(reading[.watts] == -7.2)
        #expect(reading.battery.state == .drawingWhileConnected)
        #expect(reading.battery.confirmedLoadDeficit == false)
        #expect(reading.battery.explanation(watts: reading[.watts]) == L10n.text("Core.battery.drawingWhileConnected"))
        data["BatteryPower"] = 0
        data["charging"] = 0
        reading.fillBattery(data, sensors: nil, limit: .init(), health: nil, adapter: nil)
        #expect(reading[.watts] == 0 && reading.battery.state == .paused)
    }

    @Test func physicalConnectionAndFastPowerGaugesWinOverStaleReportedSource() throws {
        var raw: [String: NSNumber] = ["level": 50, "plug": 0, "external": 1, "charging": 0, "runtime": 321,
            "BatteryPower": 17500, "SystemPowerIn": 42640, "SystemLoad": 25140, "ma": 300, "mv": 11500]
        let fields: [String: Any] = ["Watts": 70, "Current": 3500, "AdapterVoltage": 20000,
                                     "UsbHvcHvcIndex": 4, "UsbHvcMenu": [["Index": 4, "MaxVoltage": 20000, "MaxCurrent": 3500]]]
        let meter = LivePower(input: 66.43, load: 79.521, battery: -13.091, fromCurrent: -12.2)
        var sample = Readings()
        var reads = 0
        func adapter() -> AdapterReport { reads += 1; return AdapterReport(fields) }
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: adapter(), live: meter)
        #expect(reads == 1)
        #expect(sample.battery.plugged == true && sample.battery.runtimeMinutes == nil)
        #expect(sample.battery.inputWatts == 66.43 && sample.battery.loadWatts == 79.521)
        #expect(sample.battery.state == .drawingWhileConnected)
        #expect(sample[.watts] == -13.091)
        #expect(sample.battery.confirmedLoadDeficit)
        let profile = try #require(sample.battery.contract)
        var previous = BatteryInfo()
        previous.present = true
        previous.plugged = false
        #expect(IslandNotice.power(from: previous, to: sample.battery) == .negotiatedPower(profile))
        raw["external"] = 0
        raw["plug"] = 1
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: adapter())
        #expect(reads == 1)
        #expect(sample.battery.state == .onBattery)
        #expect(sample.battery.inputWatts == nil && sample.battery.contract == nil)
        #expect(sample[.watts] == nil)
        let reversed = PowerFlow(connected: false, charging: false, signedWatts: 5, batteryMagnitude: 5, input: nil)
        #expect(reversed.watts == nil)
    }

    @Test func atTheDisplayedLimitTheIconDoesNotFollowTheDirectionOfEachSample() {
        var samples = History()
        var raw: [String: NSNumber] = ["level": 80, "external": 1, "charging": 0]
        let target = ChargeLimitState(value: 80, supported: [80, 85, 90, 95, 100])
        var previous: BatteryInfo?
        let values = [0.0, -0.282, 0, -1.91, 0, -13.091, 0, 0.22]
        for (index, watts) in values.enumerated() {
            var r = Readings()
            r.fillBattery(raw, sensors: nil, limit: target, health: nil, adapter: nil,
                          live: LivePower(input: 74, load: 74 - watts, battery: watts, fromCurrent: watts))
            #expect(r.battery.plugged == true && r.menuSupply == .limited)
            #expect(r[.watts] == watts)
            #expect(r.string(.supply, mode: .compact) == Supply.limited.compact)
            #expect(r.menuAccessibilityValue(.supply) == Supply.limited.title)
            #expect(r.menuAccessibilityValue(.watts) == r.string(.watts))
            if watts < 0 {
                #expect(r.battery.state == .drawingWhileConnected)
                #expect(r.string(.supply) == Supply.drawingWhileConnected.title)
            }
            #expect(IslandNotice.power(from: previous, to: r.battery) == nil)
            previous = r.battery
            samples.add(r, at: Double(index), enabled: [.battery])
        }
        #expect(samples[.watts].compactMap(\.value) == values)
        raw["external"] = 0
        var unplugged = Readings()
        unplugged.fillBattery(raw, sensors: nil, limit: target, health: nil, adapter: nil,
                              live: LivePower(battery: -1.91))
        #expect(unplugged.menuSupply == .onBattery)
        #expect(IslandNotice.power(from: previous, to: unplugged.battery) == .powerDisconnected(nil))
    }

    @Test func menuSupplyUsesOnlyAPresentConnectedBatteryAndAnActualLimit() {
        var r = Readings()
        r.battery.present = true
        r.battery.state = .drawingWhileConnected
        r.battery.plugged = true
        for limit in [80, 85, 90, 95] {
            r.battery.charge = .init(value: limit)
            r[.level] = Double(limit)
            #expect(r.menuSupply.symbol == "checkmark")
            r[.level] = Double(limit) - 0.1
            #expect(r.menuSupply == .limited && r.string(.level) == "\(limit)%")
            r[.level] = Double(limit) - 1
            #expect(r.menuSupply == .drawingWhileConnected)
            r[.level] = Double(limit) + 1
            #expect(r.menuSupply == .drawingWhileConnected)
        }
        r[.level] = 80
        for limit: Int? in [nil, 0, 85, 100] {
            r.battery.charge = .init(value: limit)
            #expect(r.menuSupply == r.battery.state)
        }
        r.battery.charge = .init(value: 80, error: "fixture")
        #expect(r.menuSupply == .drawingWhileConnected)
        r.battery.charge = .init(value: 80)
        r.battery.plugged = nil
        #expect(r.menuSupply == .drawingWhileConnected)
        r.battery.plugged = true
        r[.level] = nil
        #expect(r.menuSupply == .drawingWhileConnected)
        r.battery.charge = .init(value: 100)
        r[.level] = 100
        #expect(r.menuSupply == .drawingWhileConnected)
    }

    @Test func neverExplainPowerFromMixedOrStaleReadings() {
        let raw: [String: NSNumber] = ["external": 1, "charging": 1, "BatteryPower": -13091,
                                        "SystemPowerIn": 66430, "SystemLoad": 79521]
        for meters in [
            LivePower(input: 66.43, battery: -13.091, fromCurrent: -12.2),
            LivePower(load: 79.521, battery: -13.091, fromCurrent: -12.2),
            LivePower(input: 66.43, load: 79.521)
        ] {
            var sample = Readings()
            sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: nil, live: meters)
            #expect(sample.battery.inputWatts == 66.43 && sample.battery.loadWatts == 79.521)
            #expect(sample.battery.state == .drawingWhileConnected)
            #expect(!sample.battery.confirmedLoadDeficit)
            #expect(sample.battery.explanation(watts: sample[.watts]) == L10n.text("Core.battery.drawingWhileConnected"))
        }
    }

    @Test func liveBatteryChangesDirectionWithoutChangingAdapterOrSystemFlag() {
        let raw: [String: NSNumber] = ["level": 47, "plug": 1, "charging": 1, "toFull": 50, "BatteryPower": 575]
        var sample = Readings()
        let charging = LivePower(input: 83.83, load: 79.84, battery: 4.777, fromCurrent: 4.777)
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: nil, live: charging)
        #expect(sample.battery.state == .charging && sample.battery.minutesToFull == 50)
        #expect(sample[.watts] == 4.777)
        let draining = LivePower(input: 83.81, load: 73.89, battery: -2.368, fromCurrent: -2.37)
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: nil, live: draining)
        #expect(sample.battery.state == .drawingWhileConnected && sample.battery.minutesToFull == nil)
        #expect(sample[.watts] == -2.368)
        #expect(sample.battery.explanation(watts: sample[.watts]) == L10n.text("Core.battery.drawingWhileConnected"))
        let noSign = LivePower(input: 83.81, load: 84.01, battery: -14.1)
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: nil, live: noSign)
        #expect(sample.battery.state == .unknown && sample[.watts] == -14.1)
        let fallback = LivePower(input: .nan, load: .nan, battery: .infinity, fromCurrent: 7.2)
        sample.fillBattery(raw, sensors: nil, limit: .init(), health: nil, adapter: nil, live: fallback)
        #expect(sample.battery.state == .charging && sample[.watts] == 7.2)
    }

    @Test func realMac() async throws {
        let sampler = SystemSampler()
        let empty = await sampler.sample([])
        #expect(empty.values.isEmpty)
        let enabled = Set(PluginID.metrics)
        let first = await sampler.sample(enabled)
        #expect(first[.cpuLoad] == nil)
        try await Task.sleep(for: .milliseconds(1150))
        let observation = await sampler.sample(enabled)
        if let profile = observation.battery.contract {
            print("电源档位", profile.profile, profile.power,
                  "输入", observation.battery.inputWatts ?? .nan, "整机", observation.battery.loadWatts ?? .nan)
            #expect(observation.battery.plugged == true)
        }
        let second = await sampler.sample([.memory])
        #expect(second[.cpuLoad] == nil)
        #expect(second[.level] == nil)
        #expect(second.diskCapacity == nil)
        let cpu = try #require(observation[.cpuLoad])
        #expect((0...100).contains(cpu))
        #expect((observation[.memoryUsed] ?? 0) > 0)
        #expect((observation[.diskFree] ?? 0) > 0)
        #expect(observation[.upload] != nil)
        #expect(observation[.diskRead] != nil)
        print("本机读数", PluginID.metrics.map { id in
            id.title + " " + id.manifest.fields.map { observation.string($0) }.joined(separator: " / ")
        }.joined(separator: "\n"))
    }
}
