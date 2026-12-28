import AppKit
import BarSpaceCore
import QuartzCore
import SwiftUI
import Testing

/// Exercise the actual SwiftUI countdown without starting the driver or hiding a pointer.
@MainActor struct WipeProgressTests {
    private func animations(in layer: CALayer) -> [CABasicAnimation] {
        let own = (layer.animationKeys() ?? []).compactMap { layer.animation(forKey: $0) as? CABasicAnimation }
        return own + (layer.sublayers ?? []).flatMap { animations(in: $0) }
    }

    @Test func releaseAndRelayoutPreserveTheRealClock() throws {
        let bar = EscapeProgressBar(frame: NSRect(x: 0, y: 0, width: 136, height: 3))
        bar.layoutSubtreeIfNeeded()
        let fill = try #require(bar.layer?.sublayers?.first)
        #expect(fill.isHidden)
        #expect(bar.accessibilityRole() == .progressIndicator)
        #expect(bar.accessibilityValueDescription() == "0%")
        let start = ProcessInfo.processInfo.systemUptime - 1
        bar.update(pressedAt: start, reduceMotion: false)
        let animation = try #require(animations(in: fill).first)
        #expect(!fill.isHidden)
        #expect(fill.anchorPoint.x == 0)
        #expect(fill.allowsEdgeAntialiasing)
        #expect((bar.accessibilityValue() as? Double ?? -1) >= 1.0 / 3)
        bar.update(pressedAt: start, reduceMotion: false)
        #expect(animations(in: fill).first?.beginTime == animation.beginTime)
        bar.setFrameSize(NSSize(width: 224, height: 4))
        bar.layoutSubtreeIfNeeded()
        #expect(fill.bounds.width == 224)
        #expect(animations(in: fill).first?.beginTime == animation.beginTime)
        bar.update(pressedAt: start, reduceMotion: true)
        let reduced = try #require(animations(in: fill).first)
        #expect(abs(reduced.beginTime - animation.beginTime) < 0.03)
        #expect(reduced.preferredFrameRateRange.maximum <= 30)
        bar.update(pressedAt: nil, reduceMotion: true)
        #expect(fill.isHidden && animations(in: fill).isEmpty)
        #expect(bar.accessibilityValueDescription() == "0%")
        bar.update(pressedAt: .nan, reduceMotion: false)
        #expect(fill.isHidden)
        bar.update(pressedAt: start - WipeSession.holdInterval, reduceMotion: false)
        #expect(!fill.isHidden && animations(in: fill).isEmpty)
        #expect(bar.accessibilityValueDescription() == "100%")
    }

    @Test func heldEscapeKeepsOneContinuousAnimation() async throws {
        _ = NSApplication.shared
        let display = WipeDisplay()
        let frame = NSRect(x: 0, y: 0, width: 460, height: 260)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let cover = TimedCover(frame: frame, display: display)
        window.contentView = cover
        let root = try #require(cover.layer)
        func active() -> [CABasicAnimation] {
            animations(in: root).filter { $0.keyPath == "transform.scale.x" && $0.duration == WipeSession.holdInterval }
        }
        func publish(_ press: TimeInterval?) async throws {
            display.pressedAt = press
            #expect(cover.renew(until: ProcessInfo.processInfo.systemUptime + 0.65))
            // Let the hosting view commit the change. Poll the layer instead
            // of assuming the next frame arrives within a fixed interval.
            let deadline = ContinuousClock.now + .seconds(1)
            repeat {
                try await Task.sleep(for: .milliseconds(10))
                cover.layoutSubtreeIfNeeded()
            } while active().isEmpty != (press == nil) && ContinuousClock.now < deadline
        }
        try await publish(nil)
        #expect(active().isEmpty)
        let start = ProcessInfo.processInfo.systemUptime - 0.5
        try await publish(start)
        let fill = try #require(active().first, "Esc progress must advance between UI updates")
        #expect(active().count == 1)
        #expect((fill.fromValue as? NSNumber)?.doubleValue == 0)
        #expect((fill.toValue as? NSNumber)?.doubleValue == 1)
        let curve = try #require(fill.timingFunction)
        for index in 1...2 {
            var point = [Float](repeating: 0, count: 2)
            curve.getControlPoint(at: index, values: &point)
            #expect(point[0] == point[1])
        }
        #expect(abs((CACurrentMediaTime() - fill.beginTime) - (ProcessInfo.processInfo.systemUptime - start)) < 0.05)
        // A previous fill can still be present before SwiftUI commits a new
        // countdown. Wait for the digits themselves to change in the host.
        let host = try #require(cover.subviews.first as? NSHostingView<WipeCountdown>)
        func digits() throws -> Data {
            let bounds = host.bounds
            let top = NSRect(x: 0, y: host.isFlipped ? 0 : bounds.midY,
                             width: bounds.width, height: bounds.height / 2)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: top))
            host.cacheDisplay(in: top, to: image)
            return try #require(image.representation(using: .png, properties: [:]))
        }
        let before = try digits()
        display.seconds -= 1
        try await publish(start)
        let deadline = ContinuousClock.now + .seconds(1)
        while try digits() == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            cover.layoutSubtreeIfNeeded()
        }
        let after = try digits()
        #expect(before != after)
        #expect(active().count == 1)
        #expect(active().first?.beginTime == fill.beginTime)
        try await publish(nil)
        #expect(active().isEmpty)
        try await publish(ProcessInfo.processInfo.systemUptime)
        let again = try #require(active().first)
        #expect(again.beginTime > fill.beginTime)
        #expect(!window.isVisible)
    }
}
