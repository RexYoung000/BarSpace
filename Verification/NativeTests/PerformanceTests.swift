import AppKit
import SwiftUI
import Testing
import BarSpaceCore

@MainActor @Suite(.serialized) struct PerformanceTests {
    @Test func searchUsesInterfaceTermsAndKeepsFilters() async throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        let cases: [(PluginID, String, String)] = [
            (.cpu, "中央处理器", "processor temperature"), (.memory, "运行内存", "RAM"),
            (.disk, "硬盘", "hard drive"), (.network, "网速", "network speed"),
            (.battery, "电池健康", "wattage"), (.wipe, "清屏", "keyboard lock"),
            (.wechat, "聊天记录", "chat history"), (.shelf, "剪贴板", "clipboard"),
            (.awake, "防休眠", "keep awake"), (.screenshot, "打码", "redact")
        ]
        for (id, zh, en) in cases {
            let term = expectedLabel(zh, en)
            #expect(PluginFilter.all.bundled(in: model, query: term).map(\.id) == [id])
            #expect(PluginFilter.all.bundled(in: model, query: id.title).contains { $0.id == id })
        }
        let awake = expectedLabel("防休眠", "Keep Awake")
        #expect(PluginFilter.active.bundled(in: model, query: awake).isEmpty)
        #expect(PluginFilter.disabled.bundled(in: model, query: awake).map(\.id) == [.awake])
        #expect(PluginFilter.setup.bundled(in: model, query: awake).isEmpty)
        #expect(PluginFilter.all.bundled(in: model, query: Field.download.title).map(\.id) == [.network])
        #expect(PluginFilter.all.bundled(in: model, query: "").count == cases.count)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let example = try PluginExample.export(to: folder)
        let store = model.community
        store.start()
        let clock = try await store.prepare(example, replacing: nil)
        let term = expectedLabel("时区", "time zone")
        #expect(clock.manifest.matches(term))
        store.confirm(clock, replacing: nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.pending.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(PluginFilter.active.community(in: store, query: term).map(\.id) == [clock.id])
        store.setEnabled(clock.id, false)
        #expect(PluginFilter.active.community(in: store, query: term).isEmpty)
        #expect(PluginFilter.disabled.community(in: store, query: term).map(\.id) == [clock.id])
        let file = example.appendingPathComponent("plugin.json")
        var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        raw.removeValue(forKey: "keywords")
        try JSONSerialization.data(withJSONObject: raw).write(to: file)
        let old = try LocalPlugin.load(example)
        #expect(old.manifest.matches("507") && !old.manifest.matches(term))
        let invalid: [Any] = [NSNull(), ["en": [""]], ["en": ["a\nb"]], ["en": Array(repeating: "x", count: 17)],
                              ["zh-Hans": [String(repeating: "a", count: 41)]], ["bad": ["x"]], ["en": "x"]]
        for item in invalid {
            raw["keywords"] = item
            try JSONSerialization.data(withJSONObject: raw).write(to: file)
            #expect(throws: LocalPluginError.self) { try LocalPlugin.load(example) }
        }
    }

    @Test func reloadingSameValueUpdatesSpokenPluginName() async throws {
        let store = CommunityPlugins(directory: nil)
        var names: [String] = []
        store.onChange = { [weak store] in
            if let name = store?.menu.first?.name { names.append(name) }
        }
        store.start()
        defer { store.stop() }
        for name in ["Original", "Renamed"] {
            let item = LocalPlugin(manifest: .init(apiVersion: 1, id: "example.constant", name: name, author: "Test",
                                                   version: "1.0.0", entry: "index.js", locations: ["menu"], permissions: []),
                                   source: "function render(){ return 'ok' }")
            store.confirm(item, replacing: store.installed.first?.id)
            let deadline = ContinuousClock.now + .seconds(5)
            while !store.pending.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(store.menu.first?.name == name)
            #expect(names.last == name)
        }
    }

    @Test func hidingSettingsKeepsSearchAndEditor() async throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        model.change { $0.setEnabled(.wipe, false); $0.setEnabled(.wechat, false) }
        model.page = .plugins
        let query = expectedLabel("网速", "network speed")
        model.focusCommunity = query
        let navigation = SettingsNavigation()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 914, height: 706),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = NSHostingView(rootView: SettingsRoot(model: model, navigation: navigation))
        view.sizingOptions = []
        window.contentView = view
        func layout() async throws -> [NSView] {
            func children(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { children($0) } }
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            view.layoutSubtreeIfNeeded()
            return children(view)
        }
        let initial = try await layout()
        #expect(initial.compactMap { $0 as? NSTextField }.contains { $0.stringValue == query })
        navigation.presenting = false
        let hidden = try await layout()
        #expect(!hidden.contains { $0 is NSSegmentedControl })
        navigation.presenting = true
        let restored = try await layout()
        #expect(restored.compactMap { $0 as? NSTextField }.contains { $0.stringValue == query })
        model.page = .menu
        model.menuEditor = .individual
        model.editMetric = .battery
        _ = try await layout()
        navigation.presenting = false
        _ = try await layout()
        navigation.presenting = true
        let visible = try await layout()
        #expect(model.menuEditor == .individual && model.editMetric == .battery)
        #expect(visible.contains { $0 is NSSegmentedControl })
        #expect(!window.isVisible)
    }

    @Test func skipOnlyUnchangedMenuPixels() throws {
        var prefs = Preferences()
        prefs.pairs = []
        for id in PluginID.metrics { prefs.show(id, at: .menu, id == .cpu) }
        var sample = Readings()
        sample[.cpuLoad] = 12.31
        var art = BarDrawing(prefs, sample, History())
        let original = try #require(art.image().tiffRepresentation)
        sample[.cpuLoad] = 12.42
        sample[.memoryUsed] = 200
        sample.updatedAt = .now
        let identical = art.refresh(sample, History())
        #expect(!identical && art.image().tiffRepresentation == original)
        sample[.cpuLoad] = 13
        let changed = art.refresh(sample, History())
        #expect(changed && art.image().tiffRepresentation != original)
        prefs.singles[.cpu]?.mark = .sparkline
        var history = History()
        history.add(sample, at: 1, enabled: [.cpu])
        art = BarDrawing(prefs, sample, history)
        history.add(sample, at: 2, enabled: [.cpu])
        let moved = art.refresh(sample, history)
        #expect(moved)
        prefs.show(.cpu, at: .menu, false)
        prefs.show(.battery, at: .menu, true)
        sample[.level] = 70.1
        art = BarDrawing(prefs, sample, history)
        sample[.level] = 70.2
        let changedRing = art.refresh(sample, history)
        #expect(changedRing)
        sample.battery.state = .charging
        let changedSymbol = art.refresh(sample, history)
        #expect(changedSymbol)
        prefs.show(.battery, at: .menu, false)
        prefs.show(.network, at: .menu, true)
        prefs.networkWidth = .fitted
        sample[.upload] = 1
        art = BarDrawing(prefs, sample, history)
        sample[.upload] = 12000000
        let rateChanged = art.refresh(sample, history)
        #expect(rateChanged && art.geometry == BarDrawing(prefs, sample, history).geometry)
        let oldLabel = art.description
        sample[.upload] = 12_200_000
        let compactChanged = art.refresh(sample, history)
        #expect(!compactChanged)
        #expect(art.description != oldLabel && art.description.contains("12.2 MB/s"))
    }
}
