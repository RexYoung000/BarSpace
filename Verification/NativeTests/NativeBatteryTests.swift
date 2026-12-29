import AppKit
import SwiftUI
import Testing
import BarSpaceCore

@Suite("原生电池详情交互", .serialized)
@MainActor struct NativeBatteryTests {
    enum Input: CaseIterable, Sendable {
        case click, drag, interruptedDrag, arrows, escape, focusLoss, focusTransfer, dragFocusTransfer, accessibility, navigation
    }

    @MainActor private final class Navigation: AppActions {
        var routes: [PanelRoute] = []
        var closes = 0
        func showPanel(_ route: PanelRoute) { routes.append(route) }
        func hidePanel() { closes += 1 }
        func openSettings() { Issue.record("不应打开设置") }
        func showPermissionDrag(_ destination: String) { Issue.record("不应请求权限") }
        func startWipe(_ duration: WipeDuration) { Issue.record("不应启动擦拭") }
        func returnToPanel(_ route: PanelRoute) { Issue.record("不应从设置返回") }
        func showPreview(_ route: PanelRoute, from anchor: MenuAnchor) { Issue.record("不应打开预览") }
        func movePreview(_ route: PanelRoute, to anchor: MenuAnchor) {}
        func didSample() { Issue.record("不应启动采样") }
        func changedPreferences(from previous: Preferences) { Issue.record("不应更改偏好") }
        func notice(_ info: IslandNotice) {}
    }

    private func withPanel(_ body: (NSPanel, Navigation, () -> [[Int]]) throws -> Void) throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        let controller = PanelController(model)
        defer { controller.close(); model.stop() }
        let navigation = Navigation()
        model.actions = navigation
        var submissions: [[Int]] = []
        model.onChargeSubmission = { submissions.append([$0, $1]) }

        var sample = Readings()
        sample.battery.present = true
        sample.battery.state = .onBattery
        sample.battery.charge = .init(value: 95, supported: [80, 85, 90, 95, 100])
        model.setBatteryPreview(sample, history: History())
        let screen = try #require(NSScreen.screens.first)
        let area = screen.visibleFrame
        let anchor = MenuAnchor(screen: screen, column: .init(x: area.midX, y: area.maxY, width: 24, height: 1))
        let panel = controller.prepare(.detail(.battery), anchor: anchor)
        panel.contentView?.layoutSubtreeIfNeeded()
        try #require(!panel.isVisible && !panel.isKeyWindow && model.panel == .detail(.battery))
        try #require(submissions.isEmpty && model.readings.battery.charge.writable)
        try body(panel, navigation, { submissions })
        #expect(model.readings.battery == sample.battery)
        #expect(!model.busyCharging && model.chargeError == nil && model.readings.unavailable[.battery] == nil)
        #expect(!panel.isVisible && !panel.isKeyWindow)
    }

    @Test(.enabled("减少透明度时沿用原面板") {
        await MainActor.run { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    })
    @available(macOS 26, *)
    func reducedTransparencyFallback() throws {
        try withPanel { panel, _, submissions in
            #expect(panel.contentView is NSHostingView<PanelView>)
            #expect(submissions().isEmpty)
        }
    }

    @Test(.enabled("原生详情要求未开启减少透明度") {
        await MainActor.run { !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    }, arguments: Input.allCases)
    @available(macOS 26, *)
    func interaction(_ input: Input) throws {
        try withPanel { panel, navigation, submissions in
            let root = try #require(panel.contentView as? NativeBatteryRoot)
            let view: NativeBatteryView = root.battery
            try #require(view.window === panel)
            let elements = try #require(view.accessibilityChildren() as? [NSAccessibilityElement])
            let limits = elements.filter { $0.accessibilityIdentifier() == "BarSpace.ChargeLimit" }
            try #require(limits.count == 1)
            let slider = limits[0]
            try #require(slider.accessibilityRole() == .slider)
            #expect(slider.accessibilityLabel()?.isEmpty == false)
            #expect(slider.accessibilityValue() as? String == "95%")

            @MainActor func mouse(_ type: NSEvent.EventType, _ fraction: CGFloat) throws {
                let rect = panel.convertFromScreen(slider.accessibilityFrame())
                try #require(!rect.isEmpty)
                let point = CGPoint(x: rect.minX + fraction * rect.width, y: rect.midY)
                let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                switch type {
                case .leftMouseDown:
                    try #require(root.hitTest(point) === view)
                    view.mouseDown(with: event)
                case .leftMouseDragged: view.mouseDragged(with: event)
                case .leftMouseUp: view.mouseUp(with: event)
                default: Issue.record("非预期指针事件")
                }
            }

            @MainActor func key(_ type: NSEvent.EventType, _ code: UInt16, repeatKey: Bool = false) throws {
                try #require(panel.firstResponder === view)
                let text = code == 123 ? "\u{F702}" : code == 125 ? "\u{F701}" : "\u{1B}"
                let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeatKey, keyCode: code))
                if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
            }

            switch input {
            case .click:
                try mouse(.leftMouseDown, 0.7)
                try mouse(.leftMouseUp, 0.7)
                try mouse(.leftMouseDown, 0.5)
                #expect(submissions().isEmpty)
                try mouse(.leftMouseUp, 0.5)
                #expect(submissions() == [[90, 95]])
            case .drag, .interruptedDrag:
                try mouse(.leftMouseDown, 0.9)
                try mouse(.leftMouseDragged, 0.1)
                #expect(slider.accessibilityValue() as? String == "80%")
                #expect(submissions().isEmpty)
                if input == .interruptedDrag {
                    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
                }
                try mouse(.leftMouseUp, 0.1)
                try mouse(.leftMouseUp, 0.1)
                #expect(submissions() == (input == .drag ? [[80, 95]] : []))
                #expect(slider.accessibilityValue() as? String == "95%")
            case .arrows, .escape:
                slider.setAccessibilityFocused(true)
                try key(.keyDown, 123)
                #expect(slider.accessibilityValue() as? String == "90%")
                if input == .escape {
                    try key(.keyDown, 53)
                    try key(.keyDown, 123, repeatKey: true)
                    try key(.keyUp, 123)
                    #expect(submissions().isEmpty && navigation.closes == 0)
                } else {
                    try key(.keyDown, 123, repeatKey: true)
                    try key(.keyDown, 125)
                    try key(.keyUp, 123)
                    #expect(submissions().isEmpty)
                    try key(.keyUp, 125)
                    #expect(submissions() == [[80, 95]])
                }
                #expect(slider.accessibilityValue() as? String == "95%")
            case .focusLoss, .focusTransfer, .dragFocusTransfer:
                let button = try #require(elements.first { $0.accessibilityRole() == .button })
                slider.setAccessibilityFocused(true)
                if input == .dragFocusTransfer {
                    try mouse(.leftMouseDown, 0.7)
                    try mouse(.leftMouseDragged, 0.5)
                } else {
                    try key(.keyDown, 123)
                }
                #expect(slider.accessibilityValue() as? String == "90%")
                if input == .focusLoss { slider.setAccessibilityFocused(false) }
                else { button.setAccessibilityFocused(true) }
                #expect(slider.accessibilityValue() as? String == "95%")
                if input == .dragFocusTransfer { try mouse(.leftMouseUp, 0.5) }
                else { try key(.keyUp, 123) }
                #expect(submissions().isEmpty)
                slider.setAccessibilityFocused(true)
                try key(.keyDown, 123)
                try key(.keyUp, 123)
                #expect(submissions() == [[90, 95]])
            case .accessibility:
                #expect(slider.accessibilityPerformIncrement())
                #expect(submissions() == [[100, 95]])
                #expect(slider.accessibilityPerformDecrement())
                #expect(submissions() == [[100, 95], [90, 95]])
            case .navigation:
                let buttons = elements.filter { $0.accessibilityRole() == .button }
                let back = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("UI.panel.back") })
                let close = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("UI.panel.close") })
                #expect(back.accessibilityPerformPress())
                #expect(navigation.routes == [.overview] && navigation.closes == 0)
                #expect(close.accessibilityPerformPress())
                #expect(navigation.closes == 1 && submissions().isEmpty)
            }
        }
    }

    @Test(.enabled("自适应尺寸与绘制需要原生玻璃") {
        await MainActor.run { !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    })
    @available(macOS 26, *)
    func liveUpdatesAndGeometry() async throws {
        let model = AppModel()
        try #require(model.testing)
        let controller = PanelController(model)
        defer { controller.close(); model.stop() }
        let screen = try #require(NSScreen.screens.first)
        let area = screen.visibleFrame
        let anchor = MenuAnchor(screen: screen, column: CGRect(x: area.midX, y: area.maxY, width: 24, height: 1))
        var r = Readings()
        r.battery.present = true
        r.battery.state = .onBattery
        r.battery.charge = .init(value: 95, supported: [80,85,90,95,100])
        var history = History()
        for i in 0...60 {
            r[.watts] = Double(i % 5) + 1
            history.add(r, at: Double(i), enabled: [.battery])
        }
        model.setBatteryPreview(r, history: history)
        let window = controller.prepare(.detail(.battery), anchor: anchor)
        let root = try #require(window.contentView as? NativeBatteryRoot)
        let battery = root.battery
        let start = window.frame
        let nodes = try #require(battery.accessibilityChildren() as? [NSAccessibilityElement])
        let slider = try #require(nodes.first { $0.accessibilityRole() == .slider })
        let actual = try #require(battery.layer)
        let thumb = NSPoint(x: 220,y: 360)
        @MainActor func move(_ point: NSPoint) throws {
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved,
                 location: battery.convert(point, to: nil), modifierFlags: [],
                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                 context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            battery.mouseMoved(with: event)
            battery.updateLayer()
        }
        @MainActor func images() throws -> (AnyObject, AnyObject, AnyObject) {
            battery.updateLayer()
            let layers = try #require(actual.sublayers)
            try #require(layers.count >= 3)
            return (try #require(actual.contents) as AnyObject, try #require(layers[0].contents) as AnyObject,
                    try #require(layers[2].contents) as AnyObject)
        }
        let initial = try images()
        try move(thumb)
        let selected = try images()
        #expect(initial.0 === selected.0 && initial.1 === selected.1 && initial.2 !== selected.2)
        try move(NSPoint(x: 220.1,y: 360))
        let nearby = try images()
        #expect(nearby.2 === selected.2)
        for i in 0..<30 { try move(NSPoint(x: 75 + i * 9, y: 355)) }
        try move(NSPoint(x: 375, y: 24))
        let after = try images()
        #expect(after.0 === initial.0 && after.1 === initial.1)
        r[.watts] = 3.6
        history.add(r, at: 61, enabled: [.battery])
        model.setBatteryPreview(r, history: history)
        try await Task.sleep(for: .milliseconds(100))
        let renewed = try images()
        #expect(renewed.0 === after.0 && renewed.1 !== after.1)
        r.battery.state = .unknown
        model.setBatteryPreview(r, history: history)
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.frame.height > start.height)
        #expect(window.frame.maxY == start.maxY)
        #expect(window.contentView === root)
        let updated = try #require(battery.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(updated.contains { $0 === slider })
        slider.setAccessibilityFocused(true)
        model.setBatteryPreview(r, history: history, busy: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.contentView === root)
        #expect(!slider.isAccessibilityEnabled())
        #expect(!slider.accessibilityPerformDecrement())
        #expect(battery.subviews.contains { $0 is NSProgressIndicator })
        r.battery.charge = .init(value: 85, supported: [80,85,90,95,100])
        r.battery.state = .onBattery
        model.setBatteryPreview(r, history: history)
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.frame == start)
        #expect(slider.isAccessibilityEnabled())
        #expect(slider.accessibilityValue() as? String == "85%")
        #expect(!battery.subviews.contains { $0 is NSProgressIndicator })
        let moved = MenuAnchor(screen: screen, column: CGRect(x: area.minX + 21, y: area.maxY, width: 24, height: 1))
        controller.reposition(moved)
        #expect(abs((root.tip ?? -1) + window.frame.minX - moved.column.midX) <= 1)
        r.battery.charge = .init(value: nil, error: "Unavailable")
        model.setBatteryPreview(r, history: history)
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.contentView is NSHostingView<PanelView>)
        #expect(!window.isVisible)
    }

    @Test(.enabled("原生面板的透明度、错误与短屏降级") {
        await MainActor.run { !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    })
    @available(macOS 26, *)
    func opacityAndFallbacks() async throws {
        let model = AppModel()
        try #require(model.testing)
        let controller = PanelController(model)
        defer { controller.close(); model.stop() }
        let screen = try #require(NSScreen.screens.first)
        let area = screen.visibleFrame
        let anchor = MenuAnchor(screen: screen, column: .init(x: area.midX, y: area.maxY, width: 24, height: 1))
        var sample = Readings()
        sample.battery.present = true
        sample.battery.state = .onBattery
        sample.battery.charge = .init(value: 95, supported: [80, 90, 95, 100])
        model.setBatteryPreview(sample, history: History())
        let panel = controller.prepare(.detail(.battery), anchor: anchor)
        let root = try #require(panel.contentView as? NativeBatteryRoot)
        let glass = try #require(root.subviews.first { $0 is NSGlassEffectView })
        model.change { $0.panelOpacity = 70 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(glass.alphaValue - 0.70) < 0.001)
        #expect(root.battery.alphaValue == 1)
        model.setBatteryPreview(sample, history: History(), busy: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(panel.contentView === root)
        let message = String(repeating: "Charge failed. ", count: 10)
        model.setBatteryPreview(sample, history: History(), error: message)
        try await Task.sleep(for: .milliseconds(150))
        let fallback = try #require(panel.contentView as? NSHostingView<PanelView>)
        #expect(fallback.rootView.model.chargeError == message)
        #expect(fallback.rootView.route == .detail(.battery))
        #expect(abs(panel.frame.maxY - anchor.column.minY + 3) <= 1)
        model.setBatteryPreview(sample, history: History())
        controller.close()
        let reopened = controller.prepare(.detail(.battery), anchor: anchor)
        #expect(reopened.contentView is NativeBatteryRoot)
        let low = MenuAnchor(screen: screen, column: .init(x: area.midX, y: area.minY + 350, width: 24, height: 1))
        controller.reposition(low)
        try await Task.sleep(for: .milliseconds(100))
        let short = try #require(reopened.contentView as? NSHostingView<PanelView>)
        #expect(short.rootView.size.height > short.rootView.size.maximum)
        #expect(reopened.frame.minY >= area.minY + 5)
        #expect(!reopened.isVisible)
    }

    @Test(.enabled("原生玻璃面板资源回收") {
        await MainActor.run { !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    })
    @available(macOS 26, *)
    func nativeReleaseAndRouteChange() async throws {
        weak var original: NativeBatteryRoot?
        weak var contents: NativeBatteryView?
        let model = AppModel()
        try #require(model.testing)
        let controller = PanelController(model)
        defer { controller.close(); model.stop() }
        let screen = try #require(NSScreen.screens.first)
        let area = screen.visibleFrame
        let anchor = MenuAnchor(screen: screen, column: .init(x:area.midX,y:area.maxY,width:24,height:1))
        var r = Readings()
        r.battery.present = true
        r.battery.state = .charging
        r[.watts] = 2
        r.battery.charge = .init(value: 95, supported: [80,85,90,95,100])
        model.setBatteryPreview(r, history: History())
        try autoreleasepool {
            let panel = controller.prepare(.detail(.battery), anchor: anchor)
            let root = try #require(panel.contentView as? NativeBatteryRoot)
            original = root
            contents = root.battery
            _ = root.battery.accessibilityChildren()
            r.battery.charge = .init(value: nil)
            model.setBatteryPreview(r, history: History())
            let same = controller.prepare(.detail(.cpu), anchor: anchor)
            #expect(same === panel && same.contentView !== root)
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(original == nil && contents == nil)
        #expect(model.panel == .detail(.cpu))
        controller.close()
    }
}
