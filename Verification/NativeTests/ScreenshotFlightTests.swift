import AppKit
import BarSpaceCore
import Testing

@MainActor private final class LegacyScreenshotSink: ScreenshotOutput {
    var count = 0
    func publishScreenshot(png: Data, saveToShelf: Bool) async throws -> ScreenshotReceipt {
        count += 1
        return .saved
    }
}

@MainActor private final class FlippedSelectionView: NSView {
    override var isFlipped: Bool { true }
}

@Suite("截图暂存反馈", .serialized)
@MainActor struct ScreenshotFlightTests {
    @Test func legacySinkKeepsItsToast() async throws {
        let legacy = LegacyScreenshotSink()
        let output: any ScreenshotOutput = legacy
        let delivery = try await output.deliverScreenshot(png: Data(), saveToShelf: true, submission: nil)
        #expect(legacy.count == 1 && delivery.receipt == .saved && !delivery.feedbackHandled)
    }

    @Test func flippedSelectionUsesWindowAndScreenPoints() throws {
        let screen = try #require(NSScreen.main)
        let bounds = CGRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY - 90, width: 320, height: 180)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = FlippedSelectionView(frame: CGRect(origin: .zero, size: bounds.size))
        window.contentView = view
        let selection = CGRect(x: 12, y: 24, width: 203, height: 67)
        let origin = try #require(ScreenshotOrigin(selection: selection, in: view))
        #expect(origin.rect == CGRect(x: window.frame.minX + 12, y: window.frame.maxY - 91, width: 203, height: 67))
        #expect(origin.matches(screen))
        #expect(ScreenshotOrigin(selection: selection.offsetBy(dx: -13, dy: 0), in: view) == nil)
        window.contentView = nil
        #expect(ScreenshotOrigin(selection: selection, in: view) == nil)
    }

    @Test func frameStartsAtSelectionAndEndsAtIslandWithoutScreenSizedSurface() throws {
        let screen = CGRect(x: -3840, y: -400, width: 3840, height: 2160)
        for rect in [screen, CGRect(x: -500, y: -185, width: 212, height: 172),
                     CGRect(x: -3662, y: 220, width: 12, height: 17)] {
            let origin = try #require(ScreenshotOrigin(rect: rect, screenFrame: screen, displayID: 1))
            let target = CGPoint(x: screen.midX, y: screen.maxY - 50)
            let path = ScreenshotTrajectory(source: origin.rect, destination: target)
            let start = path.frame(at: 0), middle = path.frame(at: 0.5), end = path.frame(at: 1)
            // Recombining a fractional half-height on a negative screen can round by one ULP.
            #expect(abs(start.midX - rect.midX) <= rect.midX.ulp)
            #expect(abs(start.midY - rect.midY) <= rect.midY.ulp)
            #expect(max(start.width, start.height) <= 176 && max(end.width, end.height) <= 28)
            #expect(middle.width <= start.width && middle.width >= end.width)
            #expect(middle.midX != (rect.midX + target.x) / 2)
            #expect(end.midX == target.x && end.midY == target.y)
        }
        for bad in [CGRect.zero, screen.offsetBy(dx: -1, dy: 0), .infinite,
                    CGRect(x: CGFloat.nan, y: 1, width: 10, height: 20)] {
            #expect(ScreenshotOrigin(rect: bad, screenFrame: screen, displayID: 1) == nil)
        }
    }

    @Test func savedNoticeStaysBelowNotchAndYieldsToDrop() throws {
        let model = AppModel()
        try #require(model.testing)
        defer { model.stop() }
        let state = IslandPresentation()
        let plan = IslandGeometry(screen: CGRect(x: 0, y: 0, width: 1512, height: 982), topInset: 32,
            leading: CGRect(x: 0, y: 950, width: 656, height: 32),
            trailing: CGRect(x: 856, y: 950, width: 656, height: 32), showLeft: true, showRight: true, showMetrics: true)
        state.geometry = plan
        state.phase = .screenshot
        #expect(state.panelFrame(for: model) == plan.message && !state.phase.isOpen)
        #expect(plan.message.height - plan.headerHeight >= 32)
        state.beginFileOffer()
        #expect(!state.acceptsNotice && state.phase == .resting && state.savedThumbnail == nil)
    }
}
