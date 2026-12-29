// Appended only to the disposable Release AppDelegate by Scripts/check-clipboard.
@MainActor enum ClipboardBench {
    static let board = NSPasteboard.withUniqueName()

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    static func require(_ ok: Bool, _ detail: String) throws {
        if !ok { throw Failure(detail) }
    }

    // Parent snapshots this exact host PID before releasing each boundary.
    static func signal(_ line: String) throws {
        try FileHandle.standardOutput.write(contentsOf: Data(("clipboard," + line + "\n").utf8))
        if line != "done" {
            let ack = try FileHandle.standardInput.read(upToCount: 1)
            try require(ack == Data([43]), "Missing measurement acknowledgement")
        }
    }

    static func text(_ value: String) throws {
        _ = board.prepareForNewContents(with: [.currentHostOnly])
        try require(board.setString(value, forType: .string), "Named board write")
    }

    // Include a stall spanning the end of a short operation even if no pulse ran.
    @MainActor final class Pulse {
        var last = ProcessInfo.processInfo.systemUptime
        var maximum = 0.0
        func tick(_ period: Double) {
            let now = ProcessInfo.processInfo.systemUptime
            maximum = max(maximum, now - last - period)
            last = now
        }
    }

    static func phase(_ name: String, _ store: ShelfStore, writes: Int = 0,
                      action: @MainActor () async throws -> Void) async throws {
        try signal("start," + name)
        let samples = PerformanceCounts.samples.withLock { $0 }
        let frames = PerformanceCounts.network.withLock { $0 }
        let period = name.hasPrefix("idle-") ? 0.5 : 0.05
        let pulse = Pulse()
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(period)) } catch { return }
                pulse.tick(period)
            }
        }
        defer { heartbeat.cancel() }
        try await action()
        pulse.tick(period)
        heartbeat.cancel()
        let hits = Set(store.items.filter { $0.isRecent && $0.title.hasPrefix(name + "-") }.map(\.title))
        try require(hits.count <= writes, "Unexpected history count")
        let values = [PerformanceCounts.samples.withLock { $0 } - samples,
                      PerformanceCounts.network.withLock { $0 } - frames,
                      Int(pulse.maximum * 1e6), writes, hits.count, store.items.count, store.usedBytes]
        try signal("end," + name + "," + values.map(String.init).joined(separator: ","))
        if writes > 0 {
            try require(name.hasSuffix("-off") ? store.items.isEmpty : !hits.isEmpty,
                        "Unexpected recorder state in " + name)
        }
    }

    static let intervals = [250, 500, 1000, 2000]

    static func idle(_ store: ShelfStore) async throws {
        for (index, ms) in ([0] + intervals + [0]).enumerated() {
            store.stopRecording()
            _ = board.prepareForNewContents(with: [.currentHostOnly])
            if ms > 0 { store.startRecording(on: board, interval: Double(ms) / 1000) }
            try await Task.sleep(for: .milliseconds(300))
            let label = ms == 0 ? (index == 0 ? "before" : "after") : String(ms)
            try await phase("idle-" + label, store) {
                try await Task.sleep(for: .seconds(7))
            }
            try require(store.items.isEmpty, "Unexpected idle capture")
        }
        store.stopRecording()
    }

    static func adaptive(_ store: ShelfStore) async throws {
        for n in 1...3 {
            for enabled in (n == 2 ? [true, false] : [false, true]) {
                store.stopRecording()
                _ = board.prepareForNewContents(with: [.currentHostOnly])
                if enabled { store.startRecording(on: board) }
                try await Task.sleep(for: .milliseconds(400))
                try await phase("idle-" + (enabled ? "auto-" : "off-") + String(n), store) {
                    try await Task.sleep(for: .seconds(12))
                }
                try require(store.items.isEmpty, "Unexpected idle capture")
            }
        }
        store.stopRecording()
        try await rates(store, adaptive: true)
    }

    static func rates(_ store: ShelfStore, adaptive: Bool = false) async throws {
        for (speed, count, spacing) in [("fast", 28, 140), ("slow", 7, 1150)] {
            for ms in (adaptive ? [-1] : [0] + intervals) {
                store.stopRecording()
                store.clearHistory()
                try require(store.items.isEmpty, "History leaked across phases")
                _ = board.prepareForNewContents(with: [.currentHostOnly])
                let name = speed + "-" + (ms < 0 ? "auto" : (ms == 0 ? "off" : String(ms)))
                try await phase(name, store, writes: count) {
                    if ms < 0 { store.startRecording(on: board) }
                    if ms > 0 { store.startRecording(on: board, interval: Double(ms) / 1000) }
                    defer { store.stopRecording() }
                    for index in 0..<count {
                        if index > 0 { try await Task.sleep(for: .milliseconds(spacing)) }
                        try text(name + "-" + String(index))
                    }
                    // Identical drain window, including the slowest polling interval and control.
                    try await Task.sleep(for: .milliseconds(2500))
                }
            }
        }
        store.clearHistory()
    }

    static func image() async throws {
        let store = ShelfStore()
        defer { store.shutdown(); board.clearContents() }
        let size = 4096
        let bytes = try autoreleasepool { () throws -> Int in
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: size * 3, bitsPerPixel: 24),
                let pixels = bitmap.bitmapData else { throw Failure("Bitmap allocation") }
            var seed: UInt32 = 507
            for i in 0..<(size * size * 3) {
                seed = seed &* 1664525 &+ 1013904223
                pixels[i] = UInt8(truncatingIfNeeded: seed >> 24)
            }
            guard let data = bitmap.representation(using: .tiff, properties: [:]) else {
                throw Failure("TIFF encoding")
            }
            _ = board.prepareForNewContents(with: [.currentHostOnly])
            try require(board.setData(data, forType: .tiff), "TIFF write")
            return data.count
        }
        try await phase("image-4096", store) {
            let ok = await store.record(from: board)
            try require(ok && store.items.count == 1 && store.items.first?.kind == .image &&
                        store.usedBytes == bytes, "Image capture or byte accounting")
        }
        guard let first = store.items.first else { throw Failure("No TIFF") }
        try await phase("copy-4096", store) {
            let ok = await store.copyCurrent(first.id, to: board)
            try require(ok && board.types?.contains(.tiff) == true, "Image publish")
        }
        try await phase("drag-4096", store) {
            try require(first.dragWriter() != nil, "Image drag writer")
        }
    }

    static func full() async throws {
        let store = ShelfStore()
        defer { store.shutdown() }
        try text("protected")
        try require(store.capture(from: board), "Manual capture")
        guard let item = store.items.first, item.isPinned else { throw Failure("Manual pin") }
        try await phase("full-50", store) {
            for i in 1...60 {
                try text("history-" + String(i))
                let ok = await store.record(from: board)
                try require(ok && store.items.count == min(i + 1, 50), "History capacity")
            }
            try require(store.items.contains { $0.id == item.id && $0.isPinned } &&
                        store.items.contains { $0.title == "history-60" } &&
                        !store.items.contains { $0.title == "history-1" }, "Eviction or manual item loss")
            store.clearHistory()
            try require(store.items.map(\.id) == [item.id], "Clear removed protected item")
            for i in 1...49 {
                try text("manual-" + String(i))
                try require(store.capture(from: board), "Manual fill")
            }
            let ids = store.items.map(\.id)
            try text("overflow")
            let accepted = await store.record(from: board)
            try require(!accepted && ids.count == 50 && store.items.map(\.id) == ids, "Protected overflow")
        }
    }

    nonisolated static func fixture(_ url: URL, megabytes: Int, tag: UInt8) throws {
        let block = Data(repeating: tag, count: 1_000_000)
        try block.write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for _ in 1..<megabytes { try handle.write(contentsOf: block) }
        try handle.synchronize()
    }

    static func files(_ folder: URL) async throws {
        let store = ShelfStore()
        defer { store.cancelPin(); store.shutdown(); board.clearContents() }
        var protected = Set<UUID>()
        for (i, mb) in [330, 330, 330, 20].enumerated() {
            let url = folder.appendingPathComponent("fixture-\(i).bin")
            try await Task.detached { try fixture(url, megabytes: mb, tag: UInt8(i + 1)) }.value
            _ = board.prepareForNewContents(with: [.currentHostOnly])
            try require(board.setString(url.absoluteString, forType: .fileURL), "File URL write")
            let overflow = i == 3
            let name = overflow ? "reject-1010MB" : "pin-\((i + 1) * 330)MB"
            try await phase(name, store) {
                let ok: Bool
                if i == 0 { ok = await store.record(from: board) }
                else { ok = store.capture(from: board, filesOnly: true) }
                if ok {
                    guard let item = store.items.first(where: { $0.title == url.lastPathComponent }) else {
                        throw Failure("Missing file")
                    }
                    try require(!item.hasBackup && item.isPinned == (i != 0), "Expected reference only")
                    if i == 0 { store.togglePin(item.id) } else { store.saveBackup(item.id) }
                    let deadline = ContinuousClock.now + .seconds(20)
                    while let current = store.pinningID {
                        try require(current == item.id && (0...1).contains(store.pinProgress), "Pin progress")
                        try require(ContinuousClock.now < deadline, "Pin timeout")
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    if !overflow { protected.insert(item.id) }
                } else if !overflow { throw Failure("File capture") }
                let backups = store.items.filter { $0.hasBackup && $0.isPinned }
                try require(Set(backups.map(\.id)) == protected &&
                            store.usedBytes == min(i + 1, 3) * 330_000_000, "Backup capacity or accounting")
                if overflow { try require(store.message != nil, "Missing capacity error") }
            }
        }
    }
}

extension AppDelegate {
    func measureClipboard() async throws {
        do {
            try await runClipboardPhases()
            try ClipboardBench.signal("done")
        } catch {
            FileHandle.standardError.write(Data("Clipboard benchmark failed: \(error)\n".utf8))
        }
        NSApp.terminate(nil)
    }

    private func runClipboardPhases() async throws {
        let env = ProcessInfo.processInfo.environment
        guard model.testing, Bundle.main.bundleIdentifier?.hasPrefix("app.barspace.rehearsal.") == true,
              let directory = env["BARSPACE_BENCH_DIR"], let selection = env["BARSPACE_BENCH_GROUPS"],
              ClipboardBench.board.name != .general else { throw ClipboardBench.Failure("Isolation") }
        let groups = Set(selection.components(separatedBy: ","))
        let store = model.shelf
        defer { store.stopRecording(); ClipboardBench.board.releaseGlobally() }
        store.stopRecording()
        try await Task.sleep(for: .seconds(4))
        try ClipboardBench.require(model.readings.networkSample != nil, "No live network frame")
        if groups.contains("idle") { try await ClipboardBench.idle(store) }
        if groups.contains("adaptive") { try await ClipboardBench.adaptive(store) }
        if groups.contains("rates") { try await ClipboardBench.rates(store) }
        if groups.contains("image") { try await ClipboardBench.image() }
        if groups.contains("files") { try await ClipboardBench.files(URL(fileURLWithPath: directory)) }
        if groups.contains("full") { try await ClipboardBench.full() }
    }
}
