import AppKit
import BarSpaceCore
import SwiftUI
import Testing

@Suite("收起灵动岛的读数点击", .serialized)
@MainActor struct IslandClickTests {
    private func configure(_ controller: IslandController, model: AppModel, inset: CGFloat) throws -> IslandPresentation {
        let panel = controller.preparePanel()
        let host = try #require(panel.contentView as? IslandTrackingView)
        let state = host.rootView.state
        state.left = model.prefs.islandReadings(\.leftReadings)
        state.right = model.prefs.islandReadings(\.rightReadings)
        let plan = IslandGeometry(screen: CGRect(x: -1200, y: 0, width: 1200, height: 800),
            topInset: inset, leading: CGRect(x: -1200, y: 768, width: 512, height: 32),
            trailing: CGRect(x: -512, y: 768, width: 512, height: 32),
            leftCount: state.left.count, rightCount: state.right.count, showMetrics: true)
        state.geometry = plan
        panel.setFrame(plan.trigger, display: false)
        host.present()
        return state
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func rowEdgesAndSeamsHaveBackingBeforeHover() throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        let rect = CGRect(x: 0, y: 0, width: 70, height: 17)
        let button = IslandWingButton(frame: rect, model: model, item: IslandContent(.cpu), open: { true })
        let pixels = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 70, pixelsHigh: 17,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: pixels))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        for hovering in [false, true] {
            if hovering {
                let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    eventNumber: 0, clickCount: 0, pressure: 0))
                button.mouseEntered(with: event)
            }
            context.cgContext.clear(rect)
            button.draw(button.bounds)
            let uncovered = (0..<17).contains { y in
                (0..<70).contains { x in (pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0) < 0.02 }
            }
            #expect(!uncovered)
            let highlighted = (pixels.colorAt(x: 35, y: 8)?.alphaComponent ?? 0) > 0.1
            #expect(highlighted == hovering)
        }
    }

    @Test func actualRowsJumpWithoutFocus() throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        let controller = IslandController(model)
        defer { controller.stop(); model.stop() }
        var data = Readings()
        data.values = [.cpuLoad: 42, .memoryLoad: 78, .level: 100, .download: 0]
        model.setBatteryPreview(data, history: History())
        let left = [IslandContent(.cpu), IslandContent(.memory)]
        let right = [IslandContent(.battery, mark: .rings, iconOnly: true), IslandContent(.network, field: .download)]
        for inset in [CGFloat(32), 0] {
            for (a, b) in [(2, 2), (1, 1), (2, 1), (1, 2), (0, 1), (2, 0), (0, 0)] {
                model.change {
                    $0.leftReadings = Array(left.prefix(a))
                    $0.rightReadings = Array(right.prefix(b))
                }
                let state = try configure(controller, model: model, inset: inset)
                let plan = try #require(state.geometry)
                var routes: [PanelRoute] = []
                var anchor: CGRect?
                state.jump = { [weak state] in routes.append($0); anchor = state?.wingAnchor }
                let windows = controller.prepareWings(at: CGPoint(x: plan.compact.minX + 8, y: plan.compact.midY))
                if a + b == 0 { #expect(windows.isEmpty); continue }
                let drawing = try #require(windows.first)
                #expect(drawing.ignoresMouseEvents && drawing.frame == plan.compactSurface)
                let targets = windows.filter { !$0.ignoresMouseEvents }
                #expect(targets.count == (a > 0 ? 1 : 0) + (b > 0 ? 1 : 0))
                for target in targets {
                    #expect(target.level.rawValue > drawing.level.rawValue)
                    #expect(!target.canBecomeKey && !target.canBecomeMain && target.styleMask.contains(.nonactivatingPanel))
                    #expect(plan.compact.contains(target.frame) && !plan.trigger.intersects(target.frame))
                    let isLeft = target.frame.maxX == plan.trigger.minX
                    let items = isLeft ? state.left : state.right
                    #expect(target.frame.width == (isLeft ? plan.left : plan.right))
                    try #require(!items.isEmpty)
                    let view = try #require(target.contentView)
                    for (i, item) in items.enumerated() {
                        let y = view.bounds.height * (1 - (CGFloat(i) + 0.5) / CGFloat(items.count))
                        let point = CGPoint(x: view.bounds.midX, y: y)
                        let button = try #require(view.hitTest(point) as? IslandWingButton)
                        for x in [view.bounds.width * 0.25, view.bounds.width * 0.75] {
                            #expect(view.hitTest(CGPoint(x: x, y: y)) === button)
                        }
                        let art = IslandWingArt(item, prefs: model.prefs, readings: data, history: History())
                        #expect((view.accessibilityChildren() ?? []).contains { $0 as AnyObject === button })
                        #expect(button.accessibilityRole() == .button)
                        #expect(button.accessibilityLabel() == art.accessibilityLabel)
                        #expect(button.accessibilityValue() as? String == art.accessibilityValue)
                        let down = try mouse(.leftMouseDown, point, in: target)
                        #expect(button.acceptsFirstMouse(for: down) && !button.acceptsFirstResponder)
                        button.mouseEntered(with: down)
                        #expect(button.hovered)
                        let before = routes.count
                        button.mouseDown(with: down)
                        button.mouseUp(with: try mouse(.leftMouseUp, point, in: target))
                        #expect(routes.count == before + 1 && routes.last == .detail(item.plugin))
                        #expect(anchor == target.frame && state.wingAnchor == nil)
                        button.mouseExited(with: down)
                        #expect(!button.hovered)
                        #expect(button.accessibilityPerformPress())
                        #expect(routes.count == before + 2 && routes.last == .detail(item.plugin))
                    }
                    #expect(!target.isKeyWindow && !target.isVisible)
                }
                #expect(state.phase == .resting && !controller.preparePanel().isVisible)
            }
        }
    }

    @Test func avoidanceAndLifecycleRetireHitTargets() throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        let controller = IslandController(model)
        defer { controller.stop(); model.stop() }
        model.change { $0.leftReadings = [.init(.network, field: .upload), .init(.network, field: .download)] }
        let state = try configure(controller, model: model, inset: 32)
        let plan = try #require(state.geometry)
        let near = CGPoint(x: plan.compact.minX + 12, y: plan.compact.midY)
        let centre = CGPoint(x: plan.trigger.midX, y: near.y)
        var calls = 0
        state.jump = { _ in calls += 1 }
        let windows = controller.prepareWings(at: near)
        let drawing = try #require(windows.first?.contentView as? NSHostingView<IslandWings>)
        #expect(drawing.rootView.hasNativeButtons)
        let target = try #require(windows.first { !$0.ignoresMouseEvents })
        #expect(controller.prepareWings(at: centre).last === target)
        let host = try #require(target.contentView)
        let top = CGPoint(x: 16, y: 24), bottom = CGPoint(x: 16, y: 8)
        let first = try #require(host.hitTest(top) as? IslandWingButton)
        let second = try #require(host.hitTest(bottom) as? IslandWingButton)
        #expect(first !== second && first.accessibilityLabel() != second.accessibilityLabel())
        first.mouseDown(with: try mouse(.leftMouseDown, top, in: target))
        first.mouseUp(with: try mouse(.leftMouseUp, bottom, in: target))
        #expect(calls == 0)
        model.change { $0.islandAvoidsMenu = true }
        #expect(controller.prepareWings(at: near).isEmpty)
        #expect(!first.accessibilityPerformPress())
        let passive = controller.prepareWings(at: centre)
        #expect(passive.count == 1 && passive.first?.ignoresMouseEvents == true)
        let readings = try #require(passive.first?.contentView as? NSHostingView<IslandWings>)
        #expect(!readings.rootView.hasNativeButtons)
        #expect(controller.prepareWings(at: CGPoint(x: plan.compactSurface.minX - 4, y: near.y)).isEmpty)
        model.change { $0.islandAvoidsMenu = false }
        #expect(controller.prepareWings(at: near).count == 2)
        #expect(!first.accessibilityPerformPress())
        for phase in [IslandPhase.open, .pinned, .screenshot] {
            state.phase = phase
            #expect(controller.prepareWings(at: near).isEmpty)
            state.phase = .resting
            #expect(controller.prepareWings(at: near).count == 2)
        }
        state.beginFileOffer()
        #expect(controller.prepareWings(at: near).isEmpty)
        state.dropActive = false
        model.change { $0.show(.network, at: .island, false) }
        _ = try configure(controller, model: model, inset: 32)
        #expect(controller.prepareWings(at: near).isEmpty)
        model.change { $0.show(.network, at: .island, true) }
        _ = try configure(controller, model: model, inset: 32)
        #expect(controller.prepareWings(at: near).count == 2)
        controller.suppressed = true
        #expect(controller.prepareWings(at: near).isEmpty && calls == 0)
    }
}
