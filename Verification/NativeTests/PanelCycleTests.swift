import AppKit
import SwiftUI
import Darwin
import Foundation
import Testing
import BarSpaceCore

/// Run the production panel creation, measurement, reposition and close path.
/// Never ask the WindowServer to display a window, move focus or install monitors.
@Suite("面板连续开合与回收", .serialized)
@MainActor struct PanelCycleTests {
    private func footprint() throws -> Double {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        try #require(result == 0)
        return Double(info.ri_phys_footprint) / 1_048_576
    }

    @Test func preparedHeightMatchesNaturalContentBeforeShowing() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let area = screen.visibleFrame
        let model = AppModel()
        try #require(model.testing)
        let controller = PanelController(model)
        defer { controller.close(); model.stop() }
        let routes: [PanelRoute] = [.overview, .detail(.cpu), .detail(.battery), .detail(.network),
                                    .detail(.memory), .detail(.disk), .detail(.shelf), .detail(.wipe),
                                    .detail(.awake), .overview]
        for route in routes {
            let anchor = MenuAnchor(screen: screen,
                                    column: .init(x: area.midX, y: area.maxY, width: 24, height: 1))
            let window = controller.prepare(route, anchor: anchor)
            let frame = window.frame
            let host = try #require(window.contentView as? NSHostingView<PanelView>)
            let probe = NSHostingView(rootView: host.rootView.contents.frame(width: frame.width)
                .environment(\.displayScale, window.backingScaleFactor))
            let height = ceil(probe.fittingSize.height) + 7
            let expected = PopoverPlacement(anchor: anchor.column, panel: .init(width: 400, height: height),
                                            visible: area)
            #expect(frame == expected.frame, "Initial placement: \(route)")
            #expect(host.rootView.size.height == height)
            #expect(!window.isVisible)
        }
    }

    @Test func measuredPanelRespondsToLaterContentChanges() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let area = screen.visibleFrame
        let anchor = MenuAnchor(screen: screen, column: .init(x: area.midX, y: area.maxY, width: 24, height: 1))
        let model = AppModel()
        try #require(model.testing)
        let controller = PanelController(model)
        defer { controller.close(); model.stop() }
        model.setBatteryPreview(Readings(), history: History())
        let window = controller.prepare(.detail(.battery), anchor: anchor)
        let host = try #require(window.contentView as? NSHostingView<PanelView>)
        let initial = window.frame
        var sample = Readings()
        sample.battery.present = true
        sample.battery.charge = .init(value: 95, supported: [80, 85, 90, 95, 100])
        for value in [sample, Readings()] {
            model.setBatteryPreview(value, history: History())
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
            let probe = NSHostingView(rootView: host.rootView.contents.frame(width: 400)
                .environment(\.displayScale, window.backingScaleFactor))
            let height = ceil(probe.fittingSize.height) + 7
            let expected = PopoverPlacement(anchor: anchor.column, panel: .init(width: 400, height: height),
                                            visible: area)
            #expect(window.frame == expected.frame)
            #expect(host.rootView.size.height == height)
            #expect(!window.isVisible)
            if value.battery.present { #expect(window.frame.height > initial.height) }
            else { #expect(window.frame == initial) }
        }
    }

    @Test func offscreenPanelLifecycle() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let bounds = screen.visibleFrame
        try #require(bounds.width >= 412 && bounds.height > 300)
        let driver = TestAwakePower()
        let model = AppModel(verificationAwake: AwakeController(power: driver, lid: { .sleepsOnClose }))
        try #require(model.testing)
        let controller = PanelController(model)
        let windows = NSHashTable<NSPanel>.weakObjects()
        let bodies = NSHashTable<NSView>.weakObjects()
        var dismissed = 0
        controller.onDismiss = { dismissed += 1 }
        model.start()
        model.enabled(.awake).wrappedValue = true
        defer { controller.close(); model.stop() }
        let routes: [PanelRoute] = [.overview, .detail(.cpu), .detail(.memory), .detail(.disk),
                                    .detail(.network), .detail(.battery), .detail(.wipe),
                                    .detail(.shelf), .detail(.awake)]
        let requested = Int(ProcessInfo.processInfo.environment["BARSPACE_PANEL_CYCLES"] ?? "") ?? 0
        let count = min(3000, max(3 * routes.count, requested))
        let centers = [bounds.minX + 27, bounds.midX, bounds.maxX - 27]
        let start = ContinuousClock.now
        for i in 0..<count {
            if i.isMultiple(of: routes.count) {
                model.awake.stop()
                switch (i / routes.count) % 3 {
                case 1: model.chooseAwakeDuration(5); model.toggleAwake()
                case 2: model.chooseAwakeDuration(0); model.toggleAwake()
                default: break
                }
            }
            try autoreleasepool {
                let route = routes[i % routes.count]
                let x = centers[i % centers.count]
                let area = CGRect(x: x - 14, y: bounds.maxY + 2, width: 28, height: 22)
                let anchor = MenuAnchor(screen: screen, column: area)
                let panel = controller.prepare(route, anchor: anchor)
                windows.add(panel)
                let view = try #require(panel.contentView)
                bodies.add(view)
                view.layoutSubtreeIfNeeded()
                try #require(!panel.isKeyWindow && !panel.isVisible && !controller.isVisible)
                #expect(panel.title == expectedLabel("栏间 · ", "BarSpace · ") + route.title)
                #expect(model.panel == route)
                #expect(panel.frame.width == 400 && panel.frame.height > 50)
                #expect(panel.frame.minX >= bounds.minX + 5 && panel.frame.maxX <= bounds.maxX - 5)
                #expect(abs(area.minY - panel.frame.maxY - 3) <= 1)
                #expect(panel.frame.minY >= bounds.minY + 5)
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                #expect(bitmap.pixelsWide >= Int(panel.frame.width))
                if i.isMultiple(of: 2) {
                    let next = routes[(i + 1) % routes.count]
                    let shifted = MenuAnchor(screen: screen, column: area.offsetBy(dx: x > bounds.midX ? -12 : 12, dy: -2))
                    let same = controller.prepare(next, anchor: shifted)
                    #expect(same === panel && !same.isVisible && model.panel == next)
                    #expect(same.contentView !== view)
                    if let current = same.contentView { bodies.add(current) }
                    controller.reposition(anchor)
                    #expect(abs(area.minY - same.frame.maxY - 3) <= 1)
                }
                controller.close()
                controller.close()
                #expect(panel.contentView == nil && controller.origin == nil && model.panel == nil)
                #expect(dismissed == i + 1)
            }
            try await Task.sleep(for: .milliseconds(count > 35 ? 280 : 18))
            if count > 35, (i + 1).isMultiple(of: 60) || i == 0 {
                let trace = try footprint()
                let retained = autoreleasepool { (windows.allObjects.count, bodies.allObjects.count) }
                print("PANEL-SAMPLE \(i + 1) \(String(format: "%.3f", trace)) \(retained.0) \(retained.1)")
            }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline, autoreleasepool(invoking: {
            !windows.allObjects.isEmpty || !bodies.allObjects.isEmpty
        }) {
            try await Task.sleep(for: .milliseconds(40))
        }
        let remaining = autoreleasepool { (windows.allObjects.count, bodies.allObjects.count) }
        #expect(remaining.0 == 0)
        #expect(remaining.1 == 0)
        model.awake.stop()
        #expect(driver.acquired.count >= 2 && driver.releases == driver.acquired.count)
        print("PANEL-END \(count) \(dismissed) \(remaining.0) \(remaining.1) \(ContinuousClock.now - start)")
    }
}
