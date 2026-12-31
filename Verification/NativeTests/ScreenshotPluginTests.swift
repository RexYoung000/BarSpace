import AppKit
import BarSpaceCore
import ImageIO
import SwiftUI
import Testing

@MainActor private final class TestShortcutRegistration: ScreenshotKeyRegistration {
    var occupied: ScreenshotShortcut?
    var registered: ScreenshotShortcut?
    func register(_ shortcut: ScreenshotShortcut) -> Bool {
        guard shortcut != occupied else { return false }
        registered = shortcut
        return true
    }
    func clear() { registered = nil }
}

@MainActor private final class ShotSink: ScreenshotOutput {
    var calls: [(Data, Bool)] = []
    var answer: ScreenshotReceipt = .copied
    func publishScreenshot(png: Data, saveToShelf: Bool) async throws -> ScreenshotReceipt {
        calls.append((png, saveToShelf))
        return answer
    }
}

/// Exercise the host shelf without touching the system clipboard.
@MainActor private final class ShelfShotSink: ScreenshotOutput {
    let model = AppModel()
    let board = NSPasteboard.withUniqueName()
    var receipts: [ScreenshotReceipt] = []
    var beforeStaging: (() -> Void)?
    var lastSubmission: ScreenshotSubmission?

    func publishScreenshot(png: Data, saveToShelf: Bool) async throws -> ScreenshotReceipt {
        try await deliverScreenshot(png: png, saveToShelf: saveToShelf, submission: nil).receipt
    }

    func deliverScreenshot(png: Data, saveToShelf: Bool, submission: ScreenshotSubmission?) async throws -> ScreenshotDelivery {
        lastSubmission = submission
        beforeStaging?()
        let result = try await model.shelf.publishScreenshot(
            png: png, saveToShelf: saveToShelf, board: board, enabled: true, submission: submission
        ) { true }
        receipts.append(result)
        return ScreenshotDelivery(receipt: result, feedbackHandled: false)
    }
}

@Suite("原生截图与标注", .serialized)
@MainActor struct ScreenshotPluginTests {
    private func source(_ gray: CGFloat = 1) throws -> ShotFrame {
        let c = try #require(
            CGContext(
                data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(gray: gray, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 1280, height: 800))
        return ShotFrame(image: try #require(c.makeImage()), size: CGSize(width: 640, height: 400))
    }

    @Test func scaledCropAndOpaqueRedaction() throws {
        let white = try source()
        let black = try source(0)
        let area = CGRect(x: 30.5, y: 33.5, width: 75, height: 50)
        #expect(white.pixels(area) == CGRect(x: 61, y: 67, width: 150, height: 100))
        let cover = ShotMark(tool: .mosaic, style: ShotStyle(), a: area.origin, b: CGPoint(x: area.maxX, y: area.maxY))
        let first = try white.png(area, marks: [cover])
        let other = try black.png(area, marks: [cover])
        #expect(first == other)
        let src = try #require(CGImageSourceCreateWithData(first as CFData, nil))
        #expect(CGImageSourceGetCount(src) == 1)
        let info = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any])
        #expect(info[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(info[kCGImagePropertyExifDictionary as String] == nil)
        let flat = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(flat.width == 150 && flat.height == 100)
        #expect(flat.alphaInfo == .none || flat.alphaInfo == .noneSkipLast || flat.alphaInfo == .noneSkipFirst)
        let partial = try white.png(
            area,
            marks: [
                ShotMark(
                    tool: .mosaic, style: ShotStyle(), a: area.origin,
                    b: CGPoint(x: area.midX, y: area.midY))
            ])
        let rep = try #require(NSBitmapImageRep(data: partial))
        #expect(try #require(rep.colorAt(x: 8, y: 8)).redComponent < 0.7)
        #expect(try #require(rep.colorAt(x: 8, y: 90)).redComponent > 0.9)
    }

    @Test func clickToolTypeAndEdit() throws {
        _ = NSApplication.shared
        let sink = ShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
        let rect = CGRect(x: 44, y: 33, width: 430, height: 195)
        let view = ShotCanvas(frame: try source(), windows: [rect], controller: controller)
        let panel = NSPanel(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = view
        defer { panel.contentView = nil }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: view.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: clicks, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, 120, 86))
        view.mouseUp(with: try mouse(.leftMouseUp, 120, 86))
        #expect(view.selection == rect)
        let button = try #require(
            view.bars.first?.subviews.compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == L10n.text("Capture.text") })
        button.performClick(nil)
        #expect(view.tool == .text)
        view.mouseDown(with: try mouse(.leftMouseDown, 160, 110))
        view.mouseUp(with: try mouse(.leftMouseUp, 160, 110))
        let edit = try #require(view.edit)
        #expect(panel.firstResponder === edit.field)
        edit.field.insertText("中文输入\n第二行", replacementRange: NSRange(location: 0, length: 0))
        view.restyle { $0.alternate = true }
        #expect(panel.firstResponder === edit.field)
        view.commitText()
        #expect(view.marks.first?.text == "中文输入\n第二行")
        #expect(view.marks.first?.style.alternate == true)
        view.mouseDown(with: try mouse(.leftMouseDown, 171, 121, clicks: 2))
        #expect(view.edit != nil)
        view.endText(accept: false)
        #expect(view.marks.count == 1)
        view.undoMark(false)
        #expect(view.marks.isEmpty)
        view.undoMark(true)
        #expect(view.marks.count == 1)
        #expect(sink.calls.isEmpty)
    }

    @Test func everyToolRendersAndMoves() throws {
        let frame = try source()
        let rect = CGRect(x: 30, y: 20, width: 300, height: 240)
        let base = try frame.png(rect, marks: [])
        for tool in ShotTool.allCases {
            let a = CGPoint(x: 80, y: 60)
            let b = CGPoint(x: 180, y: 138)
            let mark = ShotMark(tool: tool, style: ShotStyle(), a: a, b: b, path: [a, b], text: "1")
            let moved = mark.moved(9, 13)
            #expect(moved.box.origin.x == mark.box.origin.x + 9)
            #expect(moved.box.origin.y == mark.box.origin.y + 13)
            #expect(try frame.png(rect, marks: [moved]) != base)
            if !mark.handles.isEmpty {
                let changed = mark.resized(0, to: CGPoint(x: 66, y: 40))
                #expect(changed != mark)
            }
        }
    }

    @Test func dragResizeAndPixelSteps() throws {
        _ = NSApplication.shared
        let sink = ShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
        let view = ShotCanvas(frame: try source(), windows: [], controller: controller)
        let panel = NSPanel(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = view
        defer { panel.contentView = nil }
        func drag(_ a: CGPoint, _ b: CGPoint, shift: Bool = false) throws {
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: view.convert(point, to: nil),
                        modifierFlags: shift ? .shift : [], timestamp: 0,
                        windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                        clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try event(.leftMouseDown, a))
            view.mouseDragged(with: try event(.leftMouseDragged, b))
            view.mouseUp(with: try event(.leftMouseUp, b))
        }
        try drag(CGPoint(x: 510, y: 220), CGPoint(x: 20, y: 25))
        let rect = try #require(view.selection)
        #expect(rect == CGRect(x: 20, y: 25, width: 490, height: 195))
        for (i, p) in rect.anchors.enumerated() {
            try drag(p, CGPoint(x: p.x + 8, y: p.y + 12))
            let opposite = (i + 4) % 8
            #expect(view.selection?.anchors[opposite] == rect.anchors[opposite])
            #expect(view.selection != rect)
            view.selection = rect
        }
        for shift in [false, true] {
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
            view.keyDown(with: key)
        }
        #expect(try #require(view.selection).minX == 25.5)
        view.choose(.rect)
        try drag(CGPoint(x: 60, y: 70), CGPoint(x: 116, y: 160), shift: true)
        let first = try #require(view.marks.first)
        #expect(first.box.width == 56 && first.box.height == 56)
        try drag(first.box.anchors[4], CGPoint(x: 166, y: 170))
        #expect(view.marks.first?.box.width == 106)
        view.undoMark(false)
        #expect(view.marks.first == first)
        #expect(sink.calls.isEmpty)
    }

    @Test func resizeCursorsAndShelfButton() throws {
        _ = NSApplication.shared
        let sink = ShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
        let view = ShotCanvas(frame: try source(), windows: [], controller: controller)
        let panel = NSPanel(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = view
        defer { panel.contentView = nil }
        let rect = CGRect(x: 30, y: 30, width: 510, height: 190)
        #expect(view.pointerCursor(at: rect.origin) === NSCursor.crosshair)
        view.selection = rect
        view.refresh()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        #expect(view.pointerCursor(at: center) === NSCursor.openHand)
        let cursors = rect.anchors.map { view.pointerCursor(at: $0) }
        for (i, point) in rect.anchors.enumerated() {
            let cursor = cursors[i]
            #expect(cursor !== NSCursor.crosshair && cursor !== NSCursor.openHand)
            #expect(cursor.image.tiffRepresentation != cursors[(i+1)%8].image.tiffRepresentation)
            view.drag = .resize(rect, i)
            #expect(view.pointerCursor(at: center) === cursor)
            view.drag = nil
            #expect(view.pointerCursor(at: center) === NSCursor.openHand)
            #expect(view.pointerCursor(at: point) === cursor)
        }
        view.drag = .resize(rect, 0)
        #expect(view.pointerCursor(at: CGPoint(x: rect.maxX + 10, y: rect.midY)) === cursors[2])
        view.drag = nil
        view.choose(.text)
        #expect(view.pointerCursor(at: center) === NSCursor.iBeam)
        let buttons = try #require(view.bars.first).subviews.compactMap { $0 as? NSButton }
        let shelf = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("Capture.shelf") })
        let save = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("Capture.save") })
        let icon = try #require(shelf.image)
        let saveIcon = try #require(save.image)
        #expect(icon.tiffRepresentation != saveIcon.tiffRepresentation)
        shelf.performClick(nil)
        #expect(controller.options.toShelf)
        #expect(sink.calls.isEmpty)
    }

    @Test func hintsFollowHoverAndClearOnRefresh() async throws {
        _ = NSApplication.shared
        let sink = ShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
        let view = ShotCanvas(frame: try source(), windows: [], controller: controller)
        let panel = NSPanel(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = view
        defer { panel.contentView = nil }
        view.selection = CGRect(x: 100, y: 60, width: 524, height: 190)
        view.choose(.text)
        view.beginText(ShotMark(tool: .text, style: ShotStyle(), a: CGPoint(x: 128, y: 94), b: .zero), at: nil)
        let editor = try #require(view.edit?.field)
        let buttons = view.bars.flatMap { $0.subviews.compactMap { $0 as? NSButton } }
        let shelf = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("Capture.shelf") })
        let save = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("Capture.save") })
        let bold = try #require(buttons.first { $0.accessibilityLabel() == L10n.text("Capture.bold") })
        let enter = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, trackingNumber: 1, userData: nil))
        let leave = try #require(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 2, trackingNumber: 1, userData: nil))
        let hint = view.toolbarHint
        shelf.mouseEntered(with: enter)
        save.mouseEntered(with: enter)
        shelf.mouseExited(with: leave)
        #expect(hint.superview == nil)
        for button in [save, shelf, bold] {
            button.mouseEntered(with: enter)
            for _ in 0..<60 where hint.superview == nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(hint.superview === view)
            #expect((hint.subviews.first as? NSTextField)?.stringValue == button.accessibilityLabel())
            #expect(view.bounds.contains(hint.frame))
            #expect(!view.bars.contains { $0.frame.intersects(hint.frame) })
            #expect(panel.firstResponder === editor)
            button.mouseExited(with: leave)
            #expect(hint.superview == nil)
        }
        shelf.mouseEntered(with: enter)
        view.refresh()
        try await Task.sleep(for: .milliseconds(300))
        #expect(hint.superview == nil)
        #expect(sink.calls.isEmpty)
    }

    @Test func shortcutValidationAndSettings() throws {
        _ = NSApplication.shared
        func key(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: 0, context: nil, characters: flags == .option ? "å" : "a",
                    charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        }
        #expect(try ScreenshotShortcut(key([])) == nil)
        #expect(try ScreenshotShortcut(key(.shift)) == nil)
        let shortcut = try #require(ScreenshotShortcut(key([.command, .shift])))
        #expect(shortcut.title == "⇧⌘A")
        let optionA = try #require(ScreenshotShortcut(key(.option)))
        #expect(optionA.title == "⌥A" && optionA.code == 0)
        let suite = "test.capture." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = ShotSink()
        let first = ScreenshotController(output: sink, defaults: defaults, clipboardRevision: { 0 }) {}
        first.assign(shortcut)
        first.assign(optionA)
        first.options.toShelf = true
        first.options[.arrow].ink = .blue
        let restored = ScreenshotController(output: sink, defaults: defaults, clipboardRevision: { 0 }) {}
        #expect(restored.shortcut == optionA)
        restored.assign(nil)
        let cleared = ScreenshotController(output: sink, defaults: defaults, clipboardRevision: { 0 }) {}
        #expect(cleared.shortcut == nil)
        #expect(restored.options.toShelf && restored.options[.arrow].ink == .blue)
        #expect(restored.options[.text].ink == .red)
        #expect(sink.calls.isEmpty)
    }

    @Test func conflictRestoresPriorBindingAndDisableReleasesIt() throws {
        _ = NSApplication.shared
        let suite = "isolated.shortcut." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = ShotSink(), registration = TestShortcutRegistration()
        func make(_ flags: NSEvent.ModifierFlags) throws -> ScreenshotShortcut {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                isARepeat: false, keyCode: 0))
            return try #require(ScreenshotShortcut(event))
        }
        let original = try make([.command, .shift]), occupied = try make(.option)
        registration.occupied = occupied
        let controller = ScreenshotController(output: sink, defaults: defaults, clipboardRevision: { 0 },
                                              registration: registration) {}
        controller.enable(true)
        defer { controller.enable(false) }
        #expect(registration.registered == nil)
        controller.assign(original)
        #expect(registration.registered == original)
        controller.recording(true)
        #expect(registration.registered == nil)
        controller.recording(false)
        for (key, code, flags) in [("c", 8, NSEvent.ModifierFlags.command), ("s", 1, .command),
                                   ("z", 6, .command), ("z", 6, [.shift, .command])] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: UInt16(code)))
            let reserved = try #require(ScreenshotShortcut(event))
            controller.assign(reserved)
            #expect(controller.issue == L10n.text("Capture.conflict"))
            #expect(controller.shortcut == original && registration.registered == original)
        }
        controller.assign(occupied)
        #expect(controller.issue == L10n.text("Capture.conflict"))
        #expect(controller.shortcut == original && registration.registered == original)
        controller.enable(false)
        #expect(registration.registered == nil)
        let next = ScreenshotController(output: sink, defaults: defaults, clipboardRevision: { 0 },
                                        registration: registration) {}
        next.enable(true)
        #expect(registration.registered == original && next.shortcut == original)
        next.assign(nil)
        #expect(registration.registered == nil && next.shortcut == nil)
        next.enable(false)
    }

    @Test func contributionAppearsInPluginSettings() async throws {
        _ = NSApplication.shared
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        #expect(!model.prefs.isEnabled(.screenshot))
        #expect(model.status(.screenshot) == .off)
        model.page = .plugin(.screenshot)
        model.change { $0.setEnabled(.screenshot, true) }
        #expect(model.screenshot.shortcut == nil && !model.screenshot.options.toShelf)
        #expect(model.status(.screenshot) == .awaiting(L10n.text("Capture.setup")))
        try await NativeLayoutTests().draw(SettingsRoot(model: model), as: "CaptureSettings",
                                           size: CGSize(width: 914, height: 706))
    }

    @Test func interruptedShortcutRecordingKeepsBinding() throws {
        _ = NSApplication.shared
        let sink = ShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0,
                windowNumber: 0, context: nil, characters: "å", charactersIgnoringModifiers: "a",
                isARepeat: false, keyCode: 0))
        let binding = try #require(ScreenshotShortcut(event))
        controller.assign(binding)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 450, height: 180),
            styleMask: .titled, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ScreenshotSettings(controller: controller))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findButton(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == binding.title { return button }
            for child in view.subviews {
                if let button = findButton(child) { return button }
            }
            return nil
        }
        let button = try #require(findButton(host))
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            button.performClick(nil)
            #expect(button.title == L10n.text("Capture.record"))
            NotificationCenter.default.post(name: name, object: window)
            #expect(button.title == binding.title)
            #expect(controller.shortcut == binding)
        }
    }

    @Test func islandPreservesLatestCopyUntilAnOlderScreenshotIsChosen() async throws {
        _ = NSApplication.shared
        let sink = ShelfShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { sink.board.changeCount }) {}
        defer {
            controller.enable(false)
            sink.model.stop()
            sink.board.releaseGlobally()
        }
        try #require(sink.model.testing)
        sink.model.change { prefs in
            prefs.island.enabled = true
            prefs.setEnabled(.shelf, true)
            prefs.show(.shelf, at: .island, true)
            prefs.clipboardRecording = false
        }
        controller.enable(true)
        let area = CGRect(x: 10, y: 10, width: 180, height: 80)
        var first: (id: UUID, data: Data)?
        for (i, save) in [true, false, true].enumerated() {
            let frame = try source(CGFloat(i) / 2)
            let canvas = ShotCanvas(frame: frame, windows: [], controller: controller)
            canvas.selection = area
            canvas.marks = [
                ShotMark(tool: .number, style: ShotStyle(), a: CGPoint(x: 40, y: 40), b: .zero, text: String(i + 1))
            ]
            let expected = try frame.png(area, marks: canvas.marks)
            controller.options.toShelf = save
            controller.finish(canvas, save: false)
            await controller.waitForCurrentJob()
            try #require(sink.receipts.count == i + 1)
            #expect(sink.receipts.last == (save ? .saved : .copied))
            let generation = sink.board.changeCount
            let layout = IslandShelfLayout(sink.model, selection: .saved)
            #expect(layout.group == .saved)
            #expect(layout.entries.count == (i == 2 ? 2 : 1))
            #expect(sink.board.changeCount == generation)
            #expect(sink.board.data(forType: .png) == expected)
            if i == 0 { first = (try #require(layout.entries.first).id, expected) }
        }
        let original = try #require(first)
        #expect(await sink.model.shelf.copyCurrent(original.id, to: sink.board))
        #expect(sink.board.data(forType: .png) == original.data)
    }

    @Test func singleFrameHandlesMissingLateAndCancelledResponses() async throws {
        let stale = try source(0).image
        let fresh = try source(1).image
        await #expect(throws: ShotFailure.timedOut) {
            _ = try await ScreenshotFrameReader.singleFrame { $0(nil, nil) }
        }
        await #expect(throws: ShotFailure.permission) {
            _ = try await ScreenshotFrameReader.singleFrame { $0(nil, ShotFailure.permission) }
        }
        var late: (@Sendable (CGImage?, Error?) -> Void)?
        await #expect(throws: ShotFailure.timedOut) {
            _ = try await ScreenshotFrameReader.singleFrame(timeout: .milliseconds(10)) { late = $0 }
        }
        let reply = try #require(late)
        let next = try await ScreenshotFrameReader.singleFrame { complete in
            reply(stale, nil)
            complete(fresh, nil)
        }
        #expect(next === fresh)
        let cancelled = Task { @MainActor in
            try await ScreenshotFrameReader.singleFrame { complete in
                withUnsafeCurrentTask { $0?.cancel() }
                complete(stale, nil)
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
    }

    enum StorageChange: CaseIterable, Sendable { case history, all, stop, resume, clearThenCopy }

    @Test(arguments: StorageChange.allCases, [false, true])
    func storageChangesAfterConfirmationWin(_ change: StorageChange, _ pin: Bool) async throws {
        _ = NSApplication.shared
        let sink = ShelfShotSink()
        let store = sink.model.shelf, board = sink.board
        let controller = ScreenshotController(
            output: sink, defaults: nil, clipboardRevision: { board.changeCount },
            storageConfirmation: { store.screenshotConfirmation }
        ) {}
        defer {
            controller.enable(false)
            sink.model.stop()
            board.releaseGlobally()
        }
        try #require(sink.model.testing)
        store.configure(true, active: false)
        let rect = CGRect(x: 5, y: 8, width: 80, height: 48)
        let frame = try source(1)
        let png = try frame.png(rect, marks: [])
        // Reusing the same pixels must not resurrect history membership on a retained pin.
        let seed = change == .history ? png : try source(0).png(rect, marks: [])
        let saved = try await store.publishScreenshot(png: seed, saveToShelf: true, board: board, enabled: true) { true }
        try #require(saved == .saved && store.items.first?.isRecent == true)
        let kept = try #require(store.items.first?.id)
        let canvas = ShotCanvas(frame: frame, windows: [], controller: controller)
        canvas.selection = rect
        controller.enable(true)
        controller.options.toShelf = pin
        controller.finish(canvas, save: false)
        // Still on the confirming MainActor turn, before the export job can run.
        try #require(controller.updateBusy)
        switch change {
        case .history, .all, .clearThenCopy:
            let history = change == .history
            try #require(store.confirmClear(historyOnly: history, ids: [kept]))
        case .stop, .resume:
            store.configure(false, active: false)
            if change == .resume { store.configure(true, active: false) }
        }
        if change == .clearThenCopy {
            board.clearContents()
            try #require(board.setString("newer", forType: .string))
        }
        let count = board.changeCount
        await controller.waitForCurrentJob()
        if change == .clearThenCopy {
            #expect(sink.receipts.isEmpty && board.changeCount == count)
            #expect(board.string(forType: .string) == "newer")
        } else {
            let expected: ScreenshotReceipt = pin ? .copiedWithWarning(L10n.text("Shelf.screenshot.notSaved")) : .copied
            #expect(sink.receipts == [expected])
            #expect(board.changeCount != count && board.data(forType: .png) == png)
        }
        let emptied = change == .all || change == .clearThenCopy
        #expect(store.items.map(\.id) == (emptied ? [] : [kept]))
        #expect(store.usedBytes == (emptied ? 0 : seed.count))
        if !emptied {
            #expect(store.items.first?.isPinned == true)
            #expect(store.items.first?.isRecent == (change != .history))
        }

        let previous = sink.receipts.count
        controller.finish(canvas, save: false)
        await controller.waitForCurrentJob()
        let fresh: ScreenshotReceipt = pin ? .saved : (change == .stop ? .copied : .recorded)
        #expect(sink.receipts.count == previous + 1 && sink.receipts.last == fresh)
        if fresh != .copied {
            #expect(store.items.first?.isPinned == (pin || change == .history))
            if change == .history { #expect(store.items.map(\.id) == [kept]) }
            #expect(store.items.first?.isRecent == (change != .stop))
        }
        #expect(board.data(forType: .png) == png)
    }

    @Test func clipboardReplacementAtHostHandoffWins() async throws {
        let sink = ShelfShotSink()
        let board = sink.board
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { board.changeCount }) {}
        defer { controller.enable(false); sink.model.stop(); board.releaseGlobally() }
        controller.enable(true)
        let canvas = ShotCanvas(frame: try source(), windows: [], controller: controller)
        canvas.selection = CGRect(x: 5, y: 5, width: 100, height: 70)
        for save in [true, false] {
            controller.options.toShelf = save
            for clear in [true, false] {
                let old = board.changeCount
                sink.beforeStaging = {
                    board.clearContents()
                    if !clear { #expect(board.setString("newer", forType: .string)) }
                }
                controller.finish(canvas, save: false)
                await controller.waitForCurrentJob()
                #expect(sink.lastSubmission?.clipboardRevision == old && board.changeCount != old)
                #expect(board.string(forType: .string) == (clear ? nil : "newer"))
                #expect(board.data(forType: .png) == nil && sink.receipts.isEmpty)
                #expect(!controller.updateBusy && sink.model.shelf.items.isEmpty)
            }
        }
        sink.beforeStaging = nil
        controller.finish(canvas, save: false)
        await controller.waitForCurrentJob()
        #expect(sink.receipts == [.copied] && board.data(forType: .png) != nil)
    }

    @Test func spaceChangeInvalidatesOnlyOldFeedbackDuringDelivery() async throws {
        let sink = ShelfShotSink()
        let board = sink.board
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { board.changeCount }) {}
        defer { controller.enable(false); sink.model.stop(); board.releaseGlobally() }
        controller.enable(true)
        controller.options.toShelf = true
        let canvas = ShotCanvas(frame: try source(), windows: [], controller: controller)
        canvas.selection = CGRect(x: 5, y: 5, width: 100, height: 70)
        for stage in 0..<3 {
            sink.beforeStaging = stage == 1 ? { controller.spaceChanged() } : nil
            controller.finish(canvas, save: false)
            if stage == 0 { controller.spaceChanged() }
            await controller.waitForCurrentJob()
            let record = try #require(sink.lastSubmission)
            #expect(controller.canShowFeedback(for: record) == (stage == 2))
            #expect(sink.receipts.count == stage + 1 && sink.receipts.last == .saved)
            #expect(board.data(forType: .png) != nil && !controller.updateBusy)
        }
    }

    @Test func newerCopyDuringExportWins() async throws {
        _ = NSApplication.shared
        let sink = ShelfShotSink()
        let board = sink.board
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { board.changeCount }) {}
        defer {
            controller.enable(false)
            sink.model.stop()
            board.releaseGlobally()
        }
        controller.enable(true)
        let canvas = ShotCanvas(frame: try source(), windows: [], controller: controller)
        canvas.selection = CGRect(x: 5, y: 8, width: 220, height: 90)
        for save in [false, true] {
            controller.options.toShelf = save
            board.clearContents()
            try #require(board.setString("before", forType: .string))
            controller.finish(canvas, save: false)
            // We still own the main actor. This write is strictly after confirmation
            // and before the export task can hand the PNG to the host.
            board.clearContents()
            try #require(board.setString("newer", forType: .string))
            let newer = board.changeCount
            await controller.waitForCurrentJob()
            #expect(board.changeCount == newer)
            #expect(board.string(forType: .string) == "newer")
            #expect(sink.receipts.isEmpty)
            #expect(sink.model.shelf.items.isEmpty)
        }
        controller.finish(canvas, save: false)
        board.clearContents()
        let cleared = board.changeCount
        await controller.waitForCurrentJob()
        #expect(board.changeCount == cleared)
        #expect(sink.receipts.isEmpty)
        #expect(sink.model.shelf.items.isEmpty)

        // The next confirmation starts with its own revision.
        controller.finish(canvas, save: false)
        await controller.waitForCurrentJob()
        #expect(sink.receipts == [.saved])
        #expect(sink.model.shelf.items.count == 1)
        #expect(board.data(forType: .png) != nil)
    }

    @Test func cancelAndDoubleConfirmation() async throws {
        _ = NSApplication.shared
        let sink = ShotSink()
        let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
        controller.enable(true)
        defer { controller.enable(false) }
        #expect(!controller.options.toShelf && controller.shortcut == nil)
        let canvas = ShotCanvas(frame: try source(), windows: [], controller: controller)
        canvas.selection = CGRect(x: 2, y: 2, width: 36, height: 45)
        controller.finish(canvas, save: false)
        controller.enable(false)
        await controller.waitForCurrentJob()
        #expect(sink.calls.isEmpty)
        controller.enable(true)
        controller.options.toShelf = true
        controller.finish(canvas, save: false)
        controller.finish(canvas, save: false)
        await controller.waitForCurrentJob()
        #expect(sink.calls.count == 1)
        #expect(sink.calls.first?.1 == true)
        let data = try #require(sink.calls.first?.0)
        #expect(NSBitmapImageRep(data: data)?.pixelsWide == 72)
        #expect(ScreenshotController.message(.copiedWithWarning("reason")).contains("reason"))
        #expect(ScreenshotController.message(.saved) != ScreenshotController.message(.recorded))
    }
}

extension ScreenshotPluginTests {
    @Test func deferStagedUpdateUntilExportQuiesces() async throws {
        for cancel in [false, true] {
            let model = AppModel()
            try #require(model.testing)
            let sink = ShotSink()
            let controller = ScreenshotController(output: sink, defaults: nil, clipboardRevision: { 0 }) {}
            model.screenshot = controller
            model.change { $0.setEnabled(.screenshot, true) }
            controller.enable(true)
            defer { controller.enable(false); model.stop() }
            let suite = "isolated.shot-update." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let ctx = UpdateContinuity.Context(application: suite, location: "/Isolated/Shot", build: 10, defaults: defaults)
            let canvas = ShotCanvas(frame: try source(), windows: [], controller: controller)
            canvas.selection = CGRect(x: 0, y: 0, width: 640, height: 400)
            model.updates.stageForVerification(model, from: ctx, to: 11)
            controller.finish(canvas, save: false)
            // Same MainActor turn: the exporter is scheduled and the shelf has no entry yet.
            #expect(!model.shelf.updateBusy)
            try #require(!model.updates.allowTermination())
            #expect(!model.updates.preparing)
            if cancel { controller.cancel() }
            await controller.waitForCurrentJob()
            #expect(sink.calls.count == (cancel ? 0 : 1))
            model.updates.stageForVerification(model, from: ctx, to: 11)
            #expect(model.updates.allowTermination())
            model.updates.finishTermination()
        }
    }

    @Test func sharedShelfAllowsFiftyPinsAndKeepsThemWhenFull() async throws {
        let sink = ShelfShotSink()
        try #require(sink.model.testing)
        defer { sink.model.stop(); sink.board.releaseGlobally() }
        let shelf = sink.model.shelf
        sink.model.change { p in
            p.setEnabled(.shelf, true)
            p.show(.shelf, at: .island, true)
            p.clipboardRecording = false
        }
        let bounds = CGRect(x: 0, y: 0, width: 50, height: 32)
        func png(_ n: Int) throws -> Data {
            try source(CGFloat(n) / 60).png(bounds, marks: [])
        }
        func pin(_ d: Data) async throws -> ScreenshotReceipt {
            try await sink.publishScreenshot(png: d, saveToShelf: true)
        }
        for n in 1...50 {
            try #require(try await pin(png(n)) == .saved)
            #expect(shelf.items.count == n)
            let pinned = shelf.items.allSatisfy { $0.isPinned }
            #expect(pinned)
        }
        let first = try #require(shelf.items.last)
        let count = shelf.usedBytes
        #expect(try await pin(png(1)) == .saved)
        #expect(shelf.items.first?.id == first.id && shelf.usedBytes == count)
        let ids = shelf.items.map(\.id)
        #expect(ids.count == 50)
        let next = try png(51)
        let response = try await pin(next)
        guard case .copiedWithWarning = response else { Issue.record("Full shelf must warn after copying"); return }
        #expect(sink.board.data(forType: .png) == next)
        #expect(shelf.items.map(\.id) == ids && shelf.usedBytes == count)
        // Test the byte ceiling without allocating a gigabyte.
        let limited = ShelfStore(byteLimit: next.count - 1)
        defer { limited.shutdown() }
        sink.board.clearContents()
        try #require(sink.board.setString("synthetic-placeholder", forType: .string))
        let tooLarge = try await limited.publishScreenshot(png: next, saveToShelf: true, board: sink.board, enabled: true) { true }
        guard case .copiedWithWarning = tooLarge else { Issue.record("Over-budget screenshot must warn"); return }
        #expect(limited.items.isEmpty && sink.board.data(forType: .png) == next)
    }
}
