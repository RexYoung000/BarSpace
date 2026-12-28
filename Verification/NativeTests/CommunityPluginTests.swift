import AppKit
import SwiftUI
import Testing
import BarSpaceCore

@Suite(.serialized) @MainActor struct CommunityPluginTests {
    private let fm = FileManager.default
    private func temporary() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(predicate())
    }

    @Test func confirmationAndRecoveryControls() async throws {
        _ = NSApplication.shared
        let root = try temporary()
        defer { try? fm.removeItem(at: root) }
        let source = try PluginExample.export(to: root)
        let store = CommunityPlugins(directory: root)
        store.start()
        defer { store.stop() }
        let plugin = try await store.prepare(source, replacing: nil)
        let value = PluginCandidate(plugin: plugin, folder: source, replacing: nil)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 430, height: 430),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        func press<V: View>(_ body: V, _ label: String) async throws {
            let view = NSHostingView(rootView: body.environment(\.accessibilityEnabled, true))
            view.sizingOptions = []
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let buttons = (view.accessibilityChildren() ?? []).map { $0 as AnyObject }
            let button = try #require(buttons.first {
                $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == label
            })
            _ = button.accessibilityPerformPress?()
            #expect(!window.isVisible)
        }
        let review = PluginConfirmation(candidate: value) { store.confirm(plugin, replacing: nil) }
        try await press(review, L10n.text("Settings.cancel"))
        #expect(store.pending.isEmpty && store.installed.isEmpty)
        try await press(review, L10n.text("Community.install"))
        try await waitFor { !store.menu.isEmpty }
        let row = try #require(store.installed.first)
        var chosen = false
        try await press(CommunityPluginRow(store: store, item: row) { chosen = true },
                        L10n.format("Community.reloadNamed", plugin.manifest.name))
        #expect(chosen)
        let invalid = LocalPlugin(manifest: plugin.manifest, source: "function render(){ throw Error() }")
        store.confirm(invalid, replacing: plugin.id)
        try await waitFor { store.message != nil }
        #expect(store.installed == [row] && store.menu.count == 1)
    }

    @Test func minuteBoundaryAndLateExit() async throws {
        let sample = Date(timeIntervalSince1970: 59.99)
        #expect(CommunityPlugins.nextDelay(sample: sample, now: .init(timeIntervalSince1970: 60.10)) == 0)
        #expect(CommunityPlugins.nextDelay(sample: sample, now: .init(timeIntervalSince1970: 59.5)) == 0.5)
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        #expect(finished.terminationStatus == 0)
        await #expect(throws: LocalPluginError.timeout) {
            try await PluginRenderer.waitForExit(finished, until: .now - .milliseconds(1),
                                                  finished: AsyncStream { $0.finish() })
        }
    }

    @Test func worldClockLifecycle() async throws {
        _ = NSApplication.shared
        let root = try temporary()
        defer { try? fm.removeItem(at: root) }
        let folder = try PluginExample.export(to: root)
        #expect(throws: (any Error).self) { try PluginExample.export(to: root) }
        let library = root.appendingPathComponent("installed")
        let model = AppModel(sharing: SharingService(testing: true), verificationStorage: .init(directory: library))
        try #require(model.testing)
        let store = model.community
        store.start()
        defer { model.stop() }
        let plugin = try await store.prepare(folder, replacing: nil)
        #expect(store.installed.isEmpty && store.pending.isEmpty)
        let id = plugin.id
        let epoch = Date(timeIntervalSince1970: 0)
        #expect(try await PluginRenderer.render(plugin, at: epoch) == "TYO 09:00")
        store.confirm(plugin, replacing: nil)
        try await waitFor { store.pending.isEmpty }
        let reading = try #require(store.menu.first)
        #expect(reading.text.hasPrefix("TYO "))
        #expect(store.status(try #require(store.installed.first)) == .ready)
        let art = BarDrawing(model.prefs, model.readings, model.history, community: store.menu)
        let cell = try #require(art.geometry.cells.last)
        #expect(art.geometry.hit(CGPoint(x: cell.frame.midX, y: 10))?.column == .community(id))
        #expect(art.image().accessibilityDescription?.contains(reading.text) == true)
        #expect(art.image(preview: true, zoom: 2).size.width == 2 * art.geometry.size.width)
        model.openCommunity(id)
        #expect(model.page == .plugins && model.focusCommunity == id)
        await #expect(throws: LocalPluginError.identity) { try await store.prepare(folder, replacing: nil) }
        await #expect(throws: LocalPluginError.identity) { try await store.prepare(folder, replacing: "different.id") }
        let script = folder.appendingPathComponent("index.js")
        let changed = plugin.source.replacingOccurrences(of: "TYO", with: "NYC")
            .replacingOccurrences(of: "Asia/Tokyo", with: "America/New_York")
        try changed.write(to: script, atomically: true, encoding: .utf8)
        #expect(store.menu.first?.text.hasPrefix("TYO ") == true)
        let update = try await store.prepare(folder, replacing: id)
        #expect(try await PluginRenderer.render(update, at: epoch) == "NYC 19:00")
        #expect(try await PluginRenderer.render(update, at: Date(timeIntervalSince1970: 181 * 86400)) == "NYC 20:00")
        store.confirm(update, replacing: id)
        try await waitFor { store.pending.isEmpty }
        #expect(store.menu.first?.text.hasPrefix("NYC ") == true)
        try "function render() { throw Error() }".write(to: script, atomically: true, encoding: .utf8)
        let broken = try await store.prepare(folder, replacing: id)
        store.confirm(broken, replacing: id)
        try await waitFor { store.pending.isEmpty }
        #expect(store.message == LocalPluginError.render.localizedDescription)
        #expect(store.menu.first?.text.hasPrefix("NYC ") == true)
        #expect(try PluginLibrary(directory: library).load().first?.plugin == update)
        store.setShown(id, false)
        #expect(store.menu.isEmpty && store.readings[id] != nil)
        if ProcessInfo.processInfo.environment["BARSPACE_CLOCK_MINUTE"] == "1" {
            let old = store.readings[id]
            let deadline = ContinuousClock.now + .seconds(65)
            while store.readings[id] == old && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(store.readings[id] != nil && store.readings[id] != old && store.menu.isEmpty)
            print("World Clock · hidden minute refresh verified")
        }
        store.setEnabled(id, false)
        #expect(store.readings.isEmpty && store.installed.first?.enabled == false)
        store.stop()
        let restored = CommunityPlugins(directory: library)
        restored.start()
        defer { restored.stop() }
        #expect(restored.installed.first?.shown == false && restored.menu.isEmpty)
        restored.setEnabled(id, true)
        try await waitFor { restored.readings[id] != nil }
        #expect(restored.menu.isEmpty)
        restored.setShown(id, true)
        #expect(restored.menu.first?.text.hasPrefix("NYC ") == true)
        restored.stop()
        #expect(restored.menu.isEmpty)
        restored.start()
        try await waitFor { !restored.menu.isEmpty }
        let slow = LocalPlugin(manifest: update.manifest, source: "function render(){ const end=Date.now()+350; while(Date.now()<end){} return 'late' }")
        restored.confirm(slow, replacing: id)
        try await Task.sleep(for: .milliseconds(80))
        restored.setEnabled(id, false)
        restored.setEnabled(id, true)
        try await waitFor { !restored.menu.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        #expect(restored.menu.first?.text.hasPrefix("NYC ") == true && restored.installed.first?.plugin == update)
        restored.confirm(slow, replacing: id)
        try await Task.sleep(for: .milliseconds(80))
        restored.remove(id)
        try await Task.sleep(for: .milliseconds(500))
        #expect(restored.installed.isEmpty && restored.menu.isEmpty && restored.pending.isEmpty)
        #expect(try PluginLibrary(directory: library).load().isEmpty)
        #expect(fm.fileExists(atPath: script.path))
    }

    @Test func sandboxAndInvalidOutput() async throws {
        let root = try temporary()
        defer { try? fm.removeItem(at: root) }
        let clock = try LocalPlugin.load(PluginExample.export(to: root))
        func run(_ source: String) async throws -> String {
            try await PluginRenderer.render(LocalPlugin(manifest: clock.manifest, source: source), at: .now)
        }
        let result = try await run("""
            function render() {
              return [typeof fetch, typeof require, typeof process, typeof ObjC, typeof document, typeof navigator]
                .every(x => x === "undefined") ? "limited" : "unexpected"
            }
            """)
        #expect(result == "limited")
        await #expect(throws: LocalPluginError.script) { try await run("function {") }
        await #expect(throws: LocalPluginError.render) { try await run("function render(){throw Error()}") }
        for value in ["true", "''", "'two\\nlines'", "'x'.repeat(17)", "'\\u202Eabc'", "'x'.repeat(120)"] {
            await #expect(throws: LocalPluginError.output) { try await run("function render(){return " + value + "}") }
        }
        let slow = Task { try await run("while (true) {}") }
        #expect(try await run("function render(){return 'other'}") == "other")
        await #expect(throws: LocalPluginError.timeout) { try await slow.value }
        #expect(try await run("function render(){return 'ok'}") == "ok")
    }

    @Test func rejectMalformedAndLinkedFiles() throws {
        let root = try temporary()
        defer { try? fm.removeItem(at: root) }
        let folder = try PluginExample.export(to: root)
        let manifest = folder.appendingPathComponent("plugin.json")
        let source = try String(contentsOf: manifest, encoding: .utf8)
        for (before, after) in [("index.js", "../index.js"), ("[]", "[\"network\"]"), ("menu", "island"),
                                ("example.barspace", "app.barspace"), ("1.0.0", "beta"), ("apiVersion\": 1", "apiVersion\": 2"),
                                ("author", "unrecognized")] {
            let invalid = source.replacingOccurrences(of: before, with: after)
            try invalid.write(to: manifest, atomically: true, encoding: .utf8)
            #expect(throws: LocalPluginError.self) { try LocalPlugin.load(folder) }
        }
        try source.write(to: manifest, atomically: true, encoding: .utf8)
        let entry = folder.appendingPathComponent("index.js")
        try Data(repeating: 65, count: 8193).write(to: entry)
        #expect(throws: LocalPluginError.files) { try LocalPlugin.load(folder) }
        try fm.removeItem(at: entry)
        try fm.createSymbolicLink(at: entry, withDestinationURL: manifest)
        #expect(throws: LocalPluginError.files) { try LocalPlugin.load(folder) }
        let bad = root.appendingPathComponent("LocalPlugins-v1.json")
        try Data("invalid".utf8).write(to: bad)
        let store = CommunityPlugins(directory: root)
        #expect(store.storageFailed)
        store.remove("bad")
        #expect(try Data(contentsOf: bad) == Data("invalid".utf8))
    }
}
