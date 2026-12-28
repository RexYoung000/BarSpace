import AppKit
import SwiftUI
import Testing

@Suite("权限页文件拖动", .serialized)
@MainActor struct PermissionDragTests {
    @Test func horizontalStripTracksThePermissionWindowAndAvoidsSystemControls() throws {
        let initial = CGRect(x: 415, y: 33, width: 740, height: 864)
        for offset in [CGPoint.zero, CGPoint(x: -1500, y: 120), CGPoint(x: 402, y: -500)] {
            let frame = initial.offsetBy(dx: offset.x, dy: offset.y)
            let strip = try #require(PermissionDragPanel.placement(settingsBounds: frame, desktopTop: 982))
            #expect(strip.minX >= frame.minX + 232)
            #expect(strip.maxX <= frame.maxX - 62)
            #expect(strip.minY == 982 - frame.maxY + 34)
            #expect(strip.width >= 6 * strip.height)
        }
        #expect(PermissionDragPanel.placement(settingsBounds: .zero, desktopTop: 982) == nil)
        #expect(PermissionDragPanel.placement(settingsBounds: CGRect(x: 0,y: 0,width: 300,height: 260), desktopTop: 982) == nil)
    }

    @Test func nativeDragAdvertisesOneRealApplicationURL() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("栏间 测试.app", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let icon = NSImage(size: CGSize(width: 36, height: 36))
        let point = NSPoint(x: 80, y: 21)
        let item = try #require(PermissionDragSource.makeItem(for: url, at: point, icon: icon))
        #expect(item.draggingFrame.midX == point.x && item.draggingFrame.midY == point.y)
        let writer = try #require(item.item as? NSPasteboardWriting)
        #expect(board.writeObjects([writer]))
        #expect(board.pasteboardItems?.count == 1)
        #expect(board.types?.contains(.fileURL) == true)
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        #expect(urls?.map(\.path) == [url.path])
        #expect(PermissionDragSource.makeItem(for: root, at: point, icon: icon) == nil)
        #expect(PermissionDragSource.makeItem(for: root.appendingPathComponent("missing.app"), at: point, icon: icon) == nil)
        #expect(PermissionDragSource.makeItem(for: URL(string: "https://example.invalid/a.app")!, at: point, icon: icon) == nil)
    }

    @Test func onlyTheTwoWipePermissionsHaveDragDestinations() {
        #expect(SettingsLink.accessibility.permissionList == expectedLabel("辅助功能", "Accessibility"))
        #expect(SettingsLink.inputMonitoring.permissionList == expectedLabel("输入监控", "Input Monitoring"))
        #expect(SettingsLink.sharing.permissionList == nil)
        #expect(SettingsLink.battery.permissionList == nil)
    }
}
