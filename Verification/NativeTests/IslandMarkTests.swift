import AppKit
import BarSpaceCore
import SwiftUI
import Testing

@Suite("灵动岛收起读数与菜单栏标记", .serialized)
@MainActor struct IslandMarkTests {
    private var sample: Readings {
        var data = Readings()
        data.values = [.upload: 1_250_000, .download: 819_000, .cpuLoad: 37, .cpuUser: 21,
                       .cpuTemperature: 51, .level: 100, .health: 83, .watts: -1.9]
        data.battery.present = true
        data.battery.plugged = true
        data.battery.charge = .init(value: 100)
        data.battery.state = .drawingWhileConnected
        return data
    }

    private func pixels(_ art: IslandWingArt) throws -> Data {
        let image: NSImage? = if case .drawing(let value) = art.graphic { value } else { nil }
        return try #require(image?.tiffRepresentation)
    }

    @Test func batteryUsesMenuSupplyAndActualDialWithoutChangingTheMenu() throws {
        _ = NSApplication.shared
        var prefs = Preferences()
        prefs.pairs = [Pair(.battery, .cpu)]
        let baseline = try #require(BarDrawing(prefs, sample, History()).image().tiffRepresentation)
        func art(_ mark: Mark?, _ data: Readings) -> IslandWingArt {
            IslandWingArt(.init(.battery, mark: mark, iconOnly: true), prefs: prefs, readings: data, history: History())
        }
        let power = art(nil, sample)
        guard case .symbol(let bolt) = power.graphic,
              case .symbol(let battery) = art(.battery, sample).graphic else {
            Issue.record("Expected separate supply and battery symbols")
            return
        }
        #expect(bolt == "bolt.fill" && battery == PluginID.battery.symbol)
        #expect(power.value == nil && power.accessibilityValue.contains(Supply.charged.title))
        let dial = art(.rings, sample)
        let full = try pixels(dial)
        var steady = sample
        steady.battery.state = .charged
        #expect(try pixels(art(.rings, steady)) == full)
        #expect(dial.accessibilityValue.contains(Supply.charged.title))
        #expect(BarDrawing(prefs, sample, History()).image().tiffRepresentation == baseline)

        prefs.singles[.battery]?.dial.inner = .field(.health)
        let nested = art(.rings, sample)
        let rings = try pixels(nested)
        #expect(rings != full)
        #expect(nested.accessibilityValue.contains(sample.menuAccessibilityValue(.health)))
        prefs.singles[.battery]?.dial.center = .field(.level)
        let numeric = try pixels(art(.rings, sample))
        #expect(numeric != rings)
        prefs.singles[.battery]?.dial.outer = .hidden
        let innerOnly = try pixels(art(.rings, sample))
        #expect(innerOnly != numeric)
        prefs.pairs = []
        #expect(try pixels(art(nil, sample)) == innerOnly)
    }

    @Test func wingDirectionUnitsAndSpeechFollowTheSelectedField() {
        var prefs = Preferences()
        prefs.lines[.cpu]?.mark = .hidden
        func art(_ item: IslandContent) -> IslandWingArt {
            IslandWingArt(item, prefs: prefs, readings: sample, history: History())
        }
        let upload = art(.init(.network, field: .upload))
        let download = art(.init(.network, field: .download, mark: .words, unit: .full))
        guard case .symbol("arrow.up") = upload.graphic,
              case .symbol("arrow.down") = art(.init(.network, field: .downloaded)).graphic,
              case .text(let down) = download.graphic,
              case .hidden = art(.init(.cpu)).graphic,
              case .symbol("cpu") = art(.init(.cpu, iconOnly: true)).graphic,
              case .text("CPU") = art(.init(.cpu, mark: .label)).graphic else {
            Issue.record("Unexpected wing mark or hidden icon-only fallback")
            return
        }
        #expect(down == L10n.text("UI.menu.download"))
        #expect(upload.value == sample.string(.upload, mode: .compact))
        #expect(download.value == sample.string(.download, mode: .full))
        #expect(upload.accessibilityLabel.contains(Field.upload.title))
        #expect(upload.accessibilityValue == sample.menuAccessibilityValue(.upload))
        #expect(art(.init(.battery, field: .supply, mark: .power)).accessibilityValue == Supply.charged.title)
        let missing = art(.init(.battery, field: .runtime, mark: .hidden))
        #expect(missing.value == nil && missing.accessibilityValue.contains(L10n.text("UI.menu.noRuntime")))
    }

    @Test func sparklineUsesMenuHistoryAndBreaksAtSamplingGaps() throws {
        _ = NSApplication.shared
        var past = History()
        func graph() -> IslandWingArt {
            IslandWingArt(.init(.cpu, field: .cpuTemperature, mark: .sparkline),
                          prefs: Preferences(), readings: sample, history: past)
        }
        let empty = try pixels(graph())
        for second in 0...21 {
            var data = sample
            data[.cpuLoad] = second.isMultiple(of: 2) ? 20 : 75
            past.add(data, at: Double(second), enabled: [.cpu])
        }
        #expect(try pixels(graph()) != empty)
        #expect(graph().accessibilityValue.contains(sample.menuAccessibilityValue(.cpuLoad)))
        past.add(sample, at: 25, enabled: [.cpu])
        #expect(try pixels(graph()) == empty)
    }

    @Test func compactBatteryWings() async throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        model.setBatteryPreview(sample, history: History())
        let readings = [IslandContent(.network, field: .upload), IslandContent(.cpu)]
        let dial = IslandContent(.battery, mark: .rings, iconOnly: true)
        let power = IslandContent(.battery, field: .level, mark: .power)

        func draw(_ left: [IslandContent], _ right: [IslandContent], inset: CGFloat, name: String) async throws {
            model.change {
                $0.leftReadings = left
                $0.rightReadings = right
            }
            let a = model.prefs.islandReadings(\.leftReadings)
            let b = model.prefs.islandReadings(\.rightReadings)
            try #require(a == left && b == right)
            let plan = IslandGeometry(screen: CGRect(x: 0, y: 0, width: 1200, height: 800),
                topInset: inset, leading: CGRect(x: 0, y: 768, width: 512, height: 32),
                trailing: CGRect(x: 688, y: 768, width: 512, height: 32),
                leftCount: a.count, rightCount: b.count, showMetrics: true)
            let view = IslandWings(model: model, left: a, right: b, geometry: plan)
            let surface = plan.compactSurface
            let bitmap = try await NativeLayoutTests().draw(view, as: name, size: surface.size)
            let scale = CGFloat(bitmap.pixelsWide) / surface.width
            func hasInk(_ x: CGFloat, _ width: CGFloat, _ y: CGFloat, _ height: CGFloat) -> Bool {
                for j in Int(y * scale)..<Int((y + height) * scale) {
                    for i in Int(x * scale)..<Int((x + width) * scale) {
                        if let color = bitmap.colorAt(x: i, y: j)?.usingColorSpace(.sRGB),
                           color.alphaComponent > 0.5, color.greenComponent > 0.25 { return true }
                    }
                }
                return false
            }
            for (items, x, width) in [(a, plan.compactReach, plan.left),
                                      (b, surface.width - plan.compactReach - plan.right, plan.right)] {
                let height = surface.height / CGFloat(items.count)
                for i in items.indices {
                    #expect(hasInk(x, width, CGFloat(i) * height, height))
                }
                if items == [dial] {
                    // The bolt occupies the centre, the full ring reaches both edges of its 20 pt square.
                    let center = x + width / 2
                    #expect(hasInk(center - 2, 4, surface.height / 2 - 3, 6))
                    #expect(hasInk(center - 10, 3, surface.height / 2 - 3, 6))
                    #expect(hasInk(center + 7, 3, surface.height / 2 - 3, 6))
                }
            }
            if plan.notched {
                #expect(!hasInk(plan.compactReach + plan.left, plan.exclusion.width, 0, surface.height))
            }
        }

        try await draw(readings, [dial], inset: 32, name: "IslandBattery")
        try await draw(readings, [dial, power], inset: 32, name: "IslandBatteryPair")
        try await draw([dial], readings, inset: 0, name: "IslandBatteryFloating")
        try await draw([power, dial], readings, inset: 0, name: "IslandBatteryPairFloating")
    }
}
