import BarSpaceCore
import BarSpaceSystem
import Foundation
import Testing

@Suite("官方插件与睡眠选项")
struct AwakeTests {
    @Test func fiveBuiltInMonitorsStayIndependentOfOptionalTools() {
        var p = Preferences()
        let active = p.activeMetrics
        #expect(PluginCatalog.all.filter { $0.origin == .system }.allSatisfy { $0.kind == .metric })
        #expect(!p.isEnabled(.awake))
        #expect(p.action(.awake, at: .island) == nil)
        p.setEnabled(.awake, true)
        #expect(p.action(.awake, at: .island) == .keepAwake)
        #expect(p.action(.awake, at: .shortcuts) == .details)
        #expect(p.action(.awake, at: .contextMenu) == .details)
        #expect(p.action(.awake, at: .menu) == nil)
        #expect(p.action(.awake, at: .sharing) == nil)
        p.show(.awake, at: .menu, true)
        p.show(.awake, at: .island, false)
        #expect(p.action(.awake, at: .island) == nil && p.action(.awake, at: .menu) == .details)
        #expect(p.menuColumns.last == .single(.awake))
        for item in PluginCatalog.all where item.origin == .official { p.setEnabled(item.id, false) }
        #expect(p.tools(at: .island).isEmpty)
        #expect(p.activeMetrics == active && active.count == 5)
        #expect(p.menuColumns == Preferences().menuColumns)
    }

    @Test func migrationDoesNotStartOrChangeExistingPlugins() throws {
        var p = Preferences()
        p.setEnabled(.wechat, false)
        p.show(.wipe, at: .menu, true)
        p.plugins.removeValue(forKey: .awake)
        let data = try JSONEncoder().encode(p)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["awakeMode"] = nil
        legacy["awakeMinutes"] = nil
        var migrated = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(migrated.awakeMinutes == 0 && migrated.awakeMode == .system)
        #expect(!migrated.isEnabled(.awake) && !migrated.isEnabled(.wechat))
        #expect(migrated.isEnabled(.shelf) && migrated.isShown(.wipe, at: .menu))
        migrated.setEnabled(.awake, true)
        migrated.awakeMode = .display
        migrated.awakeMinutes = 137
        migrated.resetMenu()
        #expect(migrated.isEnabled(.awake) && migrated.awakeMinutes == 137 && migrated.awakeMode == .display)
        #expect(try PreferencesFile.decode(PreferencesFile(migrated).data()) == migrated)
    }

    @Test func unknownDurationsCannotBecomeUnlimitedOnLoad() throws {
        for minutes in [-1, 1441, Int.max] {
            var prefs = Preferences()
            prefs.setEnabled(.awake, true)
            prefs.awakeMinutes = minutes
            let decoded = try PreferencesFile.decode(PreferencesFile(prefs).data())
            #expect(!decoded.hasValidAwakeDuration)
            #expect(decoded.awakeMinutes == minutes)
        }
    }

    @Test func individualPreviewOnlyIncludesTheChosenMetric() {
        var p = Preferences()
        for id in PluginID.allCases {
            p.setEnabled(id, true)
            p.show(id, at: .menu, true)
        }
        p.extraWidth = 40
        for id in PluginID.metrics {
            let preview = p.previewingOnly(id)
            #expect(preview.menuColumns == [.single(id)])
            #expect(preview.extraWidth == 0 && preview.pairs.isEmpty)
        }
        #expect(p.isShown(.awake, at: .menu) && p.isShown(.wipe, at: .menu) && p.extraWidth == 40)
    }

    @Test func invalidRequestsNeverReachTheSystem() async {
        await MainActor.run {
            let driver = NativeAwakePower()
            for duration in [-1, 0.1, 86401, .nan, .infinity] {
                #expect(throws: AwakeFailure.invalidDuration) { try driver.acquire(.system, seconds: duration) }
                #expect(!driver.confirms(.system))
            }
        }
    }
}
