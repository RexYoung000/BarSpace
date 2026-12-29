import BarSpaceCore
import Foundation
import Testing

@Suite("快速截图插件清单")
struct ScreenshotTests {
    @Test func optInAndMigration() throws {
        var old = Preferences()
        old.setEnabled(.awake, true)
        old.plugins.removeValue(forKey: .screenshot)
        var prefs = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(old))
        #expect(prefs.isEnabled(.awake))
        #expect(!prefs.isEnabled(.screenshot))
        #expect(prefs.action(.screenshot, at: .hotKey) == nil)
        let manifest = PluginID.screenshot.manifest
        #expect(manifest.origin == .contributed)
        #expect(manifest.requirements == [.screenCapture])
        #expect(manifest.locations.isEmpty)
        #expect(manifest.searchText.contains("capture") || manifest.searchText.contains("截屏"))
        prefs.setEnabled(.screenshot, true)
        #expect(prefs.action(.screenshot, at: .hotKey) == .capture)
        #expect(prefs.action(.screenshot, at: .generalSettings) == .settings)
        #expect(prefs.action(.screenshot, at: .island) == nil)
        #expect(prefs.activeMetrics == old.activeMetrics)
    }
}
