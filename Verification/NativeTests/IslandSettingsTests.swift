import AppKit
import BarSpaceCore
import SwiftUI
import Testing

@Suite("灵动岛和菜单栏设置", .serialized)
@MainActor struct IslandSettingsTests {
    private func configured() throws -> AppModel {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        model.page = .island
        model.islandHasNotch = true
        model.islandInfo = L10n.text("UI.island.notched")
        var sample = Readings()
        sample.values = [.cpuLoad: 75, .upload: 396_000, .level: 100]
        sample.battery.present = true
        sample.battery.state = .reportedCharging
        model.setBatteryPreview(sample, history: History())
        model.change {
            $0.leftReadings = [.init(.network, field: .upload), .init(.cpu)]
            $0.rightReadings = [.init(.battery, field: .level, mark: .rings)]
        }
        return model
    }

    @Test func controlsEditOnlyTheIntendedRows() async throws {
        let model = try configured()
        defer { model.stop() }
        let navigation = SettingsNavigation()
        let initial = model.prefs
        let menu = model.menuEditor
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 1500)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: VStack { IslandSettings(model: model, navigation: navigation) }
            .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        host.frame = bounds
        func press(_ label: String) async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(90))
            let nodes = (host.accessibilityChildren() ?? []).map { $0 as AnyObject }
            let node = try #require(nodes.first { $0.accessibilityLabel?() == label }, "Missing \(label)")
            _ = node.accessibilityPerformPress?()
            try await Task.sleep(for: .milliseconds(90))
        }
        let left = IslandSide.left.title, right = IslandSide.right.title
        let network = left + " 1 " + PluginID.network.title
        let show = L10n.format("Settings.island.show", network)
        try await press(show)
        #expect(model.prefs.leftReadings.first?.isHidden == true)
        #expect(model.prefs.islandReadings(\.leftReadings) == [IslandContent(.cpu)])
        #expect(model.prefs.isShown(.network, at: .island))
        try await press(show)
        #expect(model.prefs == initial)
        try await press(L10n.format("Settings.moveDown", network))
        #expect(model.prefs.leftReadings == Array(initial.leftReadings.reversed()))
        try await press(L10n.format("Settings.island.editPair", left))
        #expect(navigation.islandEditor == .pairs)
        try await press(L10n.format("Settings.pair.swapNamed", left))
        #expect(model.prefs == initial)
        try await press(L10n.format("Settings.island.add", right))
        #expect(model.prefs.rightReadings.count == 2)
        try await press(L10n.format("Settings.island.removeRow", right + " 2"))
        #expect(model.prefs == initial)
        navigation.islandEditor = .order
        try await press(L10n.format("Settings.menu.itemStyle", right))
        #expect(navigation.islandEditor == .individual)
        #expect(navigation.islandSlot == IslandSlot(side: .right, index: 0))
        navigation.islandEditor = .order
        try await press(L10n.text("Settings.island.swapSides"))
        #expect(model.prefs.leftReadings == initial.rightReadings)
        #expect(model.prefs.rightReadings == initial.leftReadings)
        try await press(L10n.text("Settings.island.swapSides"))
        #expect(model.prefs == initial && model.menuEditor == menu)
        #expect(!window.isVisible)
    }

    @Test func independentRingOpensDialWithoutSwitchingMenuStyle() async throws {
        let model = try configured()
        defer { model.stop() }
        let nav = SettingsNavigation()
        nav.islandEditor = .individual
        let bounds = CGRect(x: 0, y: 0, width: 620, height: 1300)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        func controls(_ view: some View) async throws -> [AnyObject] {
            let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            window.contentView = host
            host.frame = bounds
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(95))
            return (host.accessibilityChildren() ?? []).map { $0 as AnyObject }
        }
        for id in [PluginID.cpu, .memory, .disk, .battery] {
            model.page = .island
            model.change { $0.leftReadings = [.init(id, mark: .rings, iconOnly: true)] }
            let snapshot = model.prefs
            if id != .battery { #expect(snapshot.single(id).mark == .icon) }
            let nodes = try await controls(VStack { IslandSettings(model: model, navigation: nav) })
            let label = L10n.text("Settings.island.dial")
            let jump = try #require(nodes.first { $0.accessibilityLabel?() == label })
            _ = jump.accessibilityPerformPress?()
            #expect(model.page == .menu && model.menuEditor == .individual && model.editMetric == id)
            let menu = try await controls(SingleEditor(model: model) { _ in })
            for pos in [DialPosition.outer, .inner, .center] {
                #expect(menu.filter { $0.accessibilityLabel?() == pos.title && $0.accessibilityRole?() == .popUpButton }.count == 1)
            }
            #expect(model.prefs == snapshot && !window.isVisible)
            model.settingsBack = nil
            if id != .battery {
                let normal = try await controls(SingleEditor(model: model) { _ in })
                #expect(!normal.contains { $0.accessibilityLabel?() == DialPosition.outer.title })
            }
        }
    }

    @Test func matchingEditorsAndZoom() async throws {
        let model = try configured()
        defer { model.stop() }
        let app = NSApplication.shared
        let icon = app.applicationIconImage
        defer { app.applicationIconImage = icon }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let sampleIcon: NSImage = try #require(NSImage(contentsOf: root.appendingPathComponent("App/Resources/BarSpace.icns")))
        app.applicationIconImage = sampleIcon
        let nav = SettingsNavigation()
        let views = NativeLayoutTests()
        let size = CGSize(width: 914, height: 706)
        for (mode, name) in [(MenuEditor.order, "IslandOrder"), (.pairs, "IslandPairs"), (.individual, "IslandStyle")] {
            nav.islandEditor = mode
            nav.islandSlot = IslandSlot(side: .right, index: 0)
            try await views.draw(SettingsRoot(model: model, navigation: nav), as: name, size: size, dark: false)
        }
        nav.islandEditor = .order
        nav.islandZoom = 2
        #expect(nav.zoom == 1)
        let normal = IslandPreview.geometry(for: model)
        let narrow = IslandPreview.geometry(for: model, fitting: 519 / nav.islandZoom)
        #expect(narrow.compactSurface.width * nav.islandZoom <= 519)
        #expect(narrow.left == normal.left && narrow.right == normal.right)
        #expect(narrow.notched && narrow.compactReach == normal.compactReach)
        try await views.draw(SettingsRoot(model: model, navigation: nav), as: "IslandZoom",
                             size: CGSize(width: 768, height: 536))
        model.change { $0.leftReadings = [.init(.cpu, mark: .rings)] }
        model.go(.menu, edit: .cpu, back: .island)
        try await views.draw(SettingsRoot(model: model, navigation: nav), as: "IslandSharedDial", size: size)
        model.page = .island
        model.change { $0.leftReadings = []; $0.rightReadings = [] }
        nav.islandEditor = .individual
        try await views.draw(SettingsRoot(model: model, navigation: nav), as: "IslandStyleEmpty", size: size)
    }
}
