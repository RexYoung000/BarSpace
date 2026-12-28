import Foundation
import Testing
@testable import BarSpaceCore

@Suite("偏好、显示器和时间序列")
struct ConfigurationTests {
    @Test func preferencesRestorePartialVersion() throws {
        let partial = Data(#"{"version":1,"preferences":{"dock":true,"gap":6,"pairs":[]}}"#.utf8)
        let restored = try PreferencesFile.decode(partial)
        #expect(restored.dock)
        #expect(restored.gap == 6)
        #expect(restored.networkWidth == .reserved && restored.markGap == 2)
        #expect(restored.pairs.isEmpty)
        #expect(restored.singles.count == 5)
        #expect(Set(restored.plugins.keys) == Set(PluginID.allCases))
        #expect(restored.plugins[.awake]?.enabled == false)
        #expect(restored.island.enabled)
        for broken in [
            #"{"version":2,"preferences":{}}"#,
            #"{"version":1,"preferences":{"gap":"x"}}"#,
            #"{"version":1,"preferences":{"retention":0}}"#,
            #"{"version":1,"preferences":{"plugins":null}}"#,
            #"{"version":1}"#
        ] {
            #expect(throws: (any Error).self) { try PreferencesFile.decode(Data(broken.utf8)) }
        }
    }

    @Test func repositoryRecoveryIsExplicit() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        let repository = PreferencesRepository(directory: directory)
        #expect(try repository.load() == Preferences())
        #expect(!fm.fileExists(atPath: repository.url.path))
        var profile = Preferences()
        profile.island.left = .init(.network, field: .download)
        profile.singles[.battery]?.dial.center = .field(.health)
        profile.gap = 8
        profile.markGap = 5
        profile.networkWidth = .fitted
        profile.setEnabled(.network, false)
        try repository.save(profile)
        #expect(try repository.load() == profile)
        let corrupt = Data([0xff, 0xc0, 11, 42])
        try corrupt.write(to: repository.url, options: .atomic)
        #expect(throws: (any Error).self) { try repository.load() }
        #expect(try Data(contentsOf: repository.url) == corrupt)
        try repository.recover(profile)
        #expect(try repository.load() == profile)
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let backup = try #require(items.first { $0.pathExtension == "backup" })
        #expect(try Data(contentsOf: backup) == corrupt)
        #expect(items.count == 2)
    }

    @Test func resetMenuOnly() {
        var p = Preferences()
        p.gap = 7
        p.networkWidth = .fitted
        p.markGap = 5
        p.retention = .week
        p.wipeDuration = .twoMinutes
        p.island.onPowerChange = false
        p.show(.battery, at: .island, false)
        p.show(.disk, at: .overview, false)
        p.setEnabled(.cpu, false)
        p.setEnabled(.wechat, false)
        p.setEnabled(.wipe, false)
        p.show(.disk, at: .menu, true)
        p.resetMenu()
        #expect(!p.isEnabled(.cpu) && !p.isEnabled(.wechat) && !p.isEnabled(.wipe))
        #expect(!p.isShown(.battery, at: .island))
        #expect(!p.isShown(.disk, at: .overview))
        #expect(!p.isShown(.disk, at: .menu))
        #expect(p.retention == .week && p.wipeDuration == .twoMinutes)
        #expect(!p.island.onPowerChange)
        #expect(p.gap == 3)
        #expect(p.markGap == 2 && p.networkWidth == .reserved)
        #expect(p.menuColumns.first == .single(.memory))
    }

    @Test func spacingLimitsAndThreeDigitRatePromotion() {
        var p = Preferences()
        p.markGap = -1
        p.normalize()
        #expect(p.markGap == 0)
        p.markGap = 75
        p.normalize()
        #expect(p.markGap == 6)
        for (bytes, result) in [(0.0,"0B"),(999,"999B"),(1000,"1K"),(999_000,"999K"),
                                (999_999,"1M"),(1_000_000,"1M"),(1_300_000,"1.3M"),(1_000_000_000,"1G")] {
            #expect(Format.bytes(bytes, compact: true, rate: true) == result)
        }
    }

    @Test func physicalNotchAndExternalScreenPlacement() {
        let screen = CGRect(x: -1512, y: 110, width: 1512, height: 982)
        let left = CGRect(x: screen.minX, y: screen.maxY - 32, width: 663, height: 32)
        let right = CGRect(x: screen.minX + 848, y: screen.maxY - 32, width: 664, height: 32)
        for a in [false, true] {
            for b in [false, true] {
                let plan = IslandGeometry(screen: screen, topInset: 32, leading: left, trailing: right,
                                          showLeft: a, showRight: b, showMetrics: true)
                #expect(plan.notched)
                #expect(plan.trigger.minX == left.maxX && plan.trigger.maxX == right.minX)
                #expect(plan.trigger.contains(plan.exclusion))
                #expect(plan.trigger.maxY == screen.maxY)
                #expect(plan.expanded.maxY == screen.maxY)
                #expect(plan.expanded.contains(plan.compact))
                #expect(plan.compact.width == CGFloat(185 + (a ? 32 : 1) + (b ? 32 : 1)))
                #expect(plan.anchor.midX == plan.exclusion.midX)
            }
        }
        // No camera means there are native menus in the middle as well.
        for barHeight in [CGFloat(24), 32, 40] {
            for showLeft in [false, true] {
                for showRight in [false, true] {
                    let menu = CGRect(x: screen.minX, y: screen.maxY - barHeight,
                                      width: screen.width, height: barHeight)
                    let without = IslandGeometry(screen: screen, topInset: 0, leading: nil, trailing: nil,
                        showLeft: showLeft, showRight: showRight, showMetrics: true, menuBarBottom: menu.minY)
                    #expect(!without.notched && without.trigger == without.exclusion)
                    #expect(without.anchor.midX == screen.midX)
                    #expect(without.trigger.midX == screen.midX && without.trigger.width == 38)
                    #expect(without.compact.contains(without.trigger))
                    #expect(without.expanded.contains(without.compact))
                    let expectedWidth = CGFloat(38 + (showLeft ? 55 : 0) + (showRight ? 55 : 0))
                    #expect(without.compact.width == expectedWidth)
                    for frame in [without.trigger, without.compact, without.expanded, without.message] {
                        #expect(frame.maxY == menu.minY)
                        #expect(!frame.intersects(menu))
                    }
                }
            }
        }
        let cramped = PopoverPlacement(anchor: CGRect(x: -50, y: 170, width: 20, height: 22),
            panel: CGSize(width: 400, height: 584), visible: screen)
        #expect(cramped.frame.minY >= screen.minY + 6)
        #expect(cramped.frame.maxX <= screen.maxX - 6)
        #expect(cramped.arrowX + cramped.frame.minX == -40)
    }

    @Test func trendKeepsUnknownAndDropsStaleData() {
        var r = Readings()
        var h = History()
        for i in 0...80 {
            r[.cpuLoad] = i == 70 ? nil : Double(i)
            r[.level] = 50
            h.add(r, at: Double(i), enabled: [.cpu])
        }
        #expect(h[.cpuLoad].count == 61)
        #expect(h[.cpuLoad][50].value == nil)
        #expect(h[.level].isEmpty)
        h.add(r, at: 100, enabled: [.cpu])
        #expect(h[.cpuLoad].count == 1)
        h.add(r, at: 101, enabled: [])
        #expect(h.table.isEmpty)
    }

    @Test func formatAndUnknownValues() {
        var value = Readings()
        #expect(value.string(.cpuLoad) == "—")
        value[.cpuLoad] = 0
        #expect(value.string(.cpuLoad) == "0%")
        value[.cpuLoad] = .infinity
        #expect(value.string(.cpuLoad) == "—")
        #expect(Format.bytes(-1) == "—")
        #expect(Format.bytes(0, rate: true) == "0 B/s")
        #expect(Format.bytes(999_999, compact: true) == "1M")
        #expect(Format.bytes(1_024 * 1_024 * 1_024, binary: true) == "1 GB")
        value.battery.runtimeMinutes = 60
        #expect(value.string(.minutes, mode: .compact) == "00m")
        #expect(value.fraction(.minutes) == 0)
        value.battery.runtimeMinutes = 5
        #expect(value.string(.hours, mode: .compact) == "0h")
        #expect(value.string(.minutes, mode: .compact) == "05m")
        value.battery.runtimeMinutes = 0
        #expect(value.string(.duration) == "—")
    }
}
