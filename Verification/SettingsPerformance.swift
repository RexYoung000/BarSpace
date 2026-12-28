// Appended to AppDelegate.swift in a disposable Release copy by Scripts/check-performance.
import os

enum PerformanceCounts {
    static let previews = OSAllocatedUnfairLock(initialState: 0)
    static let updates = OSAllocatedUnfairLock(initialState: 0)
    static let samples = OSAllocatedUnfairLock(initialState: 0)
    static let network = OSAllocatedUnfairLock(initialState: 0)
    static let runners = OSAllocatedUnfairLock(initialState: 0)

    static func mark(_ phase: String) {
        var children = rusage()
        precondition(getrusage(RUSAGE_CHILDREN, &children) == 0)
        let childCPU = Double(children.ru_utime.tv_sec + children.ru_stime.tv_sec) +
            Double(children.ru_utime.tv_usec + children.ru_stime.tv_usec) / 1e6
        let counts = [samples, network, previews, updates, runners].map { $0.withLock { $0 } }
        let row = ([phase] + counts.map(String.init) + [String(childCPU)]).joined(separator: ",") + "\n"
        FileHandle.standardOutput.write(Data(row.utf8))
    }
}

extension AppDelegate {
    func measureSettings() async throws {
        precondition(model.testing && Bundle.main.bundleIdentifier?.hasPrefix("app.barspace.rehearsal.") == true)
        func wait(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }
        func segment(_ name: String, _ seconds: Double) async throws {
            PerformanceCounts.mark("start-" + name)
            try await wait(seconds)
            PerformanceCounts.mark("end-" + name)
        }
        try await wait(4)
        precondition(model.readings.updatedAt != nil && model.readings.networkSample != nil)
        PerformanceCounts.mark(model.statusConstrained ? "constrained" : "normal")
        if CommandLine.arguments.contains("--clocks") {
            let store = model.community
            let folder = Bundle.main.url(forResource: "WorldClock", withExtension: nil)!
            let clock = try LocalPlugin.load(folder)
            for number in 1...4 {
                let m = clock.manifest
                let sample = LocalPlugin(manifest: .init(apiVersion: 1, id: "example.clock-\(number)", name: m.name,
                    author: m.author, version: m.version, entry: m.entry, locations: m.locations, permissions: []),
                    source: clock.source)
                store.confirm(sample, replacing: nil)
                let deadline = ContinuousClock.now + .seconds(4)
                while !store.pending.isEmpty && ContinuousClock.now < deadline { try await wait(0.05) }
                if store.menu.count != number {
                    FileHandle.standardError.write(Data("clock \(number): \(store.message ?? "no error") \(store.failures)\n".utf8))
                    throw CocoaError(.fileReadUnknown)
                }
                if number == 1 || number == 4 {
                    PerformanceCounts.mark("start-clock" + String(number))
                    for _ in 0..<3 {
                        for item in store.installed { store.refresh(item.plugin) }
                        try await wait(1.5)
                        precondition(store.menu.count == number && store.failures.isEmpty)
                    }
                    PerformanceCounts.mark("end-clock" + String(number))
                }
            }
            for item in store.installed { store.setEnabled(item.id, false) }
            try await segment("disabled", 5)
            PerformanceCounts.mark("finish-clocks")
            NSApp.terminate(nil)
            return
        }
        try await segment("idle", 15)
        for round in 1...3 {
            for page in [SettingsPage.menu, .general] {
                model.page = page
                settings.open()
                let target = settings.measuredWindow
                precondition(target.isVisible && !target.isMiniaturized)
                let start = PerformanceCounts.previews.withLock { $0 }
                try await wait(2.5)
                if page == .menu { precondition(PerformanceCounts.previews.withLock { $0 } > start) }
                target.performClose(nil)
                precondition(!target.isVisible)
                try await wait(2)
                try await segment((page == .menu ? "menu" : "general") + String(round), 15)
            }
        }
        model.page = .menu
        settings.open()
        try await segment("visible", 6)
        settings.hide()
        try await wait(2)
        try await segment("hidden", 10)
        for cycle in 1...10 {
            settings.open()
            try await wait(0.45)
            settings.measuredWindow.performClose(nil)
            try await wait(0.45)
            PerformanceCounts.mark("cycle" + String(cycle))
        }
        try await segment("closed", 10)
        settings.open()
        let window = settings.measuredWindow
        try await wait(1)
        window.performMiniaturize(nil)
        try await wait(2)
        precondition(window.isMiniaturized)
        try await segment("mini", 6)
        window.deminiaturize(nil)
        try await wait(1)
        precondition(window.isVisible && !window.isMiniaturized)
        try await segment("restored", 5)
        window.performClose(nil)
        PerformanceCounts.mark(model.statusConstrained ? "finish-constrained" : "finish-normal")
        NSApp.terminate(nil)
    }
}
