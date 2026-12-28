import Foundation
import Darwin
import BarSpaceCore
import BarSpaceSystem

/// Independent read-only comparison against standard macOS tools. Print only
/// numerical observations. No addresses, computer names, file lists or network requests.
private enum CheckError: Error { case missingSource(String), systemCommand(Int32), changed, mismatch }

private func capture(_ executable: String, _ arguments: [String]) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/usr/sbin:/bin:/sbin"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let value = try pipe.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CheckError.systemCommand(process.terminationStatus) }
    return value
}
private func lines(_ command: String, _ arguments: [String]) throws -> [String] {
    String(decoding: try capture(command, arguments), as: UTF8.self)
        .split(separator: "\n").map(String.init)
}

private struct Cores {
    let busy: UInt64
    let all: UInt64

    init() throws {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var cpuCount: natural_t = 0
        var raw: processor_info_array_t?
        var words: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &raw, &words) == KERN_SUCCESS,
              let buffer = raw else { throw CheckError.missingSource("processor_info") }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: buffer), vm_size_t(words) * 4) }
        let stride = Int(CPU_STATE_MAX)
        guard Int(words) >= Int(cpuCount) * stride else { throw CheckError.missingSource("core count") }
        var total: UInt64 = 0, active: UInt64 = 0
        for index in 0..<Int(cpuCount) {
            for kind in 0..<stride {
                let amount = UInt64(UInt32(bitPattern: buffer[index * stride + kind]))
                total += amount
                if kind != Int(CPU_STATE_IDLE) { active += amount }
            }
        }
        all = total
        busy = active
    }
    func percent(since start: Self) throws -> Double {
        guard all > start.all, busy >= start.busy else { throw CheckError.changed }
        return 100 * Double(busy - start.busy) / Double(all - start.all)
    }
}

private func usedRAM() throws -> Double {
    let source = try lines("/usr/bin/vm_stat", [])
    var values = [String: Double]()
    for line in source {
        let f = line.split(separator: ":", maxSplits: 1)
        if f.count == 2, let count = Double(f[1].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))) {
            values[String(f[0])] = count
        }
    }
    guard let anon = values["Anonymous pages"], let purgeable = values["Pages purgeable"],
          let wired = values["Pages wired down"], let compressed = values["Pages occupied by compressor"]
    else { throw CheckError.missingSource("vm_stat") }
    return (anon - min(anon, purgeable) + wired + compressed) * Double(getpagesize())
}

private func availableStorage() throws -> (Double, Double) {
    let source = try lines("/bin/df", ["-k", "/System/Volumes/Data"])
    let row = source.last?.split(whereSeparator: \.isWhitespace) ?? []
    guard row.count >= 4, let all = Double(row[1]), let free = Double(row[3]) else {
        throw CheckError.missingSource("df")
    }
    return (all * 1024, free * 1024)
}

private func batteryLevel() throws -> Double? {
    let source = try lines("/usr/bin/pmset", ["-g", "batt"])
    for line in source where line.contains("%") {
        guard let percentage = line.firstIndex(of: "%") else { continue }
        let digits = line[..<percentage].reversed().prefix(while: \.isNumber).reversed()
        return Double(String(digits))
    }
    return nil
}

private struct Reference {
    let out: Double
    let incoming: Double
    let diskMB: Double
    init(nics: [String], disks: [String]) throws {
        let listing = try lines("/usr/sbin/netstat", ["-ibn"])
        var upload: Double = 0, download: Double = 0
        var seen = Set<String>()
        for line in listing {
            let row = line.split(whereSeparator: \.isWhitespace)
            guard row.count >= 10, row[2].hasPrefix("<Link#"), nics.contains(String(row[0])),
                  let received = Double(row[row.count - 5]), let sent = Double(row[row.count - 2]),
                  seen.insert(String(row[0])).inserted else { continue }
            upload += sent
            download += received
        }
        guard seen == Set(nics), !nics.isEmpty else { throw CheckError.missingSource("netstat") }
        out = upload
        incoming = download
        let measurement = try lines("/usr/sbin/iostat", ["-Id", "-n", String(disks.count)] + disks)
        guard let totals = measurement.last?.split(whereSeparator: \.isWhitespace),
              totals.count == disks.count * 3 else { throw CheckError.missingSource("iostat") }
        let columns = stride(from: 2, to: totals.count, by: 3).compactMap { Double(totals[$0]) }
        guard columns.count == disks.count else { throw CheckError.missingSource("iostat values") }
        diskMB = columns.reduce(0, +)
    }
}

private struct Window {
    let before: Reference
    let cpu: Cores
    let sample: Readings
    let after: Reference
    init(_ source: SystemSampler, nics: [String], disks: [String]) async throws {
        before = try Reference(nics: nics, disks: disks)
        cpu = try Cores()
        sample = await source.sample(Set(PluginID.metrics))
        after = try Reference(nics: nics, disks: disks)
        guard sample.interfaces == nics else { throw CheckError.changed }
    }
}

@main private enum CounterCheck {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.isEmpty {
                try await run()
            } else if args.count == 2, args[0] == "--menu-power", let count = Int(args[1]),
                      (1...120).contains(count) {
                try await menuPower(count: count)
            } else if args.count == 2, args[0] == "--sustain", let seconds = Int(args[1]),
                      (10...10800).contains(seconds) {
                try await SustainedReadings.run(seconds: seconds)
            } else {
                throw CheckError.missingSource("参数需为 --sustain 10 至 10800 秒或 --menu-power 1 至 120 次")
            }
        } catch {
            let issue = (error as? CheckError).map(String.init(describing:)) ??
                (error as? SustainedReadings.Invalid)?.rawValue ?? "系统数据读取失败"
            FileHandle.standardError.write(Data("核对未通过 · \(issue)\n".utf8))
            exit(1)
        }
    }

    static func menuPower(count: Int) async throws {
        let sampler = SystemSampler()
        defer { sampler.stopReports() }
        print("index,ac,level,limit,watts,rawSymbol,menuSymbol")
        for i in 0..<count {
            if i > 0 { try await Task.sleep(for: .seconds(1)) }
            let r = await sampler.sample([.battery])
            guard r.battery.present, let plugged = r.battery.plugged, let level = r[.level] else {
                throw CheckError.missingSource("未收到完整供电信息")
            }
            let watts = r[.watts].map { String(format: "%.3f", $0) } ?? "NA"
            let limit = r.battery.charge.value.map(String.init) ?? "NA"
            print("\(i),\(plugged ? 1 : 0),\(Format.whole(level)),\(limit),\(watts),\(r.battery.state.symbol),\(r.menuSupply.symbol)")
            if !plugged && r.menuSupply != .onBattery { throw CheckError.mismatch }
        }
    }

    static func run() async throws {
        let sampler = SystemSampler()
        defer { sampler.stopReports() }
        let initial = await sampler.sample(Set(PluginID.metrics))
        let nics = initial.interfaces
        let list = try capture("/usr/sbin/diskutil", ["list", "-plist", "physical"])
        let plist = try PropertyListSerialization.propertyList(from: list, format: nil) as? [String: Any]
        guard let devices = plist?["WholeDisks"] as? [String], !devices.isEmpty else {
            throw CheckError.missingSource("diskutil physical disks")
        }
        print("本机样本 · \(nics.count) 个物理网络接口，\(devices.count) 块物理盘")
        try await Task.sleep(for: .milliseconds(1100))
        var prior = try await Window(sampler, nics: nics, disks: devices)
        var ok = true
        for index in 1...3 {
            try await Task.sleep(for: .seconds(3))
            let next = try await Window(sampler, nics: nics, disks: devices)
            let r = next.sample
            guard let timestamp = r.updatedAt, let earlier = prior.sample.updatedAt,
                  let appCPU = r[.cpuLoad], let appUpload = r[.uploaded], let appDownload = r[.downloaded],
                  let oldUpload = prior.sample[.uploaded], let oldDownload = prior.sample[.downloaded],
                  let read = r[.diskRead], let written = r[.diskWrite],
                  let ram = r[.memoryUsed], let disk = r.diskCapacity, let free = r[.diskFree] else {
                throw CheckError.missingSource("BarSpace")
            }
            let duration = timestamp.timeIntervalSince(earlier)
            let cpu = try next.cpu.percent(since: prior.cpu)
            let ramError = abs(try usedRAM() - ram) / 1048576
            let usage = try availableStorage()
            let storageError = abs(usage.1 - free) / 1048576
            let capacityError = abs(usage.0 - disk) / 1048576
            let sent = appUpload - oldUpload, received = appDownload - oldDownload
            func within(_ value: Double, key: KeyPath<Reference, Double>, tolerance: Double = 0) -> Bool {
                let low = next.before[keyPath: key] - prior.after[keyPath: key] - tolerance
                let high = next.after[keyPath: key] - prior.before[keyPath: key] + tolerance
                return value >= low && value <= high
            }
            guard let first = prior.sample.networkSample, let last = r.networkSample else {
                throw CheckError.missingSource("NetworkSample")
            }
            let networkUsage = NetworkUsage()
            networkUsage.record(first)
            networkUsage.record(last)
            let measured = networkUsage.report(.last24Hours, ending: last.date).summary
            let network = within(sent, key: \.out) && within(received, key: \.incoming) &&
                measured.recorded && measured.partial &&
                abs((measured.first ?? last.date).timeIntervalSince(first.date)) < 0.000001 &&
                Double(measured.upload) == sent && Double(measured.download) == received
            let diskMiB = (read + written) * duration / 1048576
            let diskIO = within(diskMiB, key: \.diskMB, tolerance: Double(devices.count) * 0.03)
            let level = try batteryLevel()
            let correctLevel = level == r[.level]
            print(String(format: "第 %d 轮 · %.3f 秒 · CPU %.2f%% / 系统 %.2f%% · 内存偏差 %.2f MiB · 启动卷容量/可用偏差 %.2f/%.2f MiB",
                         index, duration, appCPU, cpu, ramError, capacityError, storageError))
            print(String(format: "网络 ↑%.0f B ↓%.0f B %@ · 物理盘 %.3f MiB / [%.3f, %.3f] %@ · 电量 %@",
                         sent, received, network ? "通过" : "越界", diskMiB,
                         next.before.diskMB - prior.after.diskMB, next.after.diskMB - prior.before.diskMB,
                         diskIO ? "通过" : "越界", correctLevel ? "通过" : "不符"))
            ok = ok && abs(appCPU - cpu) < 2.0 && ramError < 128 && capacityError < 1 && storageError < 256 &&
                network && diskIO && correctLevel
            prior = next
        }
        print("电量 \(prior.sample.string(.level))，健康 \(prior.sample.string(.health))，上限 \(prior.sample.string(.limit))，可选档位 \(prior.sample.battery.charge.supported)")
        guard ok else { throw CheckError.mismatch }
        print("PASS 同机交叉核对完成")
    }
}
