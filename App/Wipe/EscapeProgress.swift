import AppKit
import BarSpaceCore
import QuartzCore
import SwiftUI

struct EscapeProgress: NSViewRepresentable {
    let pressedAt: TimeInterval?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> EscapeProgressBar {
        EscapeProgressBar(frame: .zero)
    }

    func updateNSView(_ view: EscapeProgressBar, context: Context) {
        view.update(pressedAt: pressedAt, reduceMotion: reduceMotion)
    }
}

/// One linear fill per press. The input worker alone decides when to exit.
/// Core Animation can advance the fill even between main-thread updates.
@MainActor final class EscapeProgressBar: NSView {
    private static let fillKey = "BarSpace.escape.fill"
    private let fill = CALayer()
    private var pressedAt: TimeInterval?
    private var reduced = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let track = CALayer()
        track.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        track.masksToBounds = true
        fill.backgroundColor = NSColor.white.cgColor
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        // A 136 pt fill advances by less than a pixel per frame on ProMotion.
        fill.allowsEdgeAntialiasing = true
        fill.edgeAntialiasingMask = [.layerRightEdge]
        fill.isHidden = true
        track.addSublayer(fill)
        layer = track
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(L10n.text("UI.wipe.exitProgress"))
        setAccessibilityMinValue(0.0)
        setAccessibilityMaxValue(1.0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = bounds.height / 2
        fill.bounds = CGRect(origin: .zero, size: bounds.size)
        fill.position = CGPoint(x: bounds.minX, y: bounds.midY)
        CATransaction.commit()
    }

    private var fraction: Double {
        WipeSession.holdFraction(pressedAt: pressedAt, now: ProcessInfo.processInfo.systemUptime)
    }

    override func accessibilityValue() -> Any? { fraction }
    override func accessibilityValueDescription() -> String? { "\(Int(fraction * 100))%" }

    func update(pressedAt start: TimeInterval?, reduceMotion: Bool) {
        let start = start.flatMap { $0.isFinite ? $0 : nil }
        guard pressedAt != start || reduced != reduceMotion else { return }
        pressedAt = start
        reduced = reduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        fill.removeAnimation(forKey: Self.fillKey)
        fill.isHidden = start == nil
        guard start != nil else { return }

        // Backdate to the actual key-down so a late first frame or a display
        // change cannot start another three seconds of animation.
        let duration = WipeSession.holdInterval
        let progress = fraction
        guard progress < 1 else { return }
        let animation = CABasicAnimation(keyPath: "transform.scale.x")
        animation.fromValue = 0.0
        animation.toValue = 1.0
        animation.duration = duration
        animation.beginTime = fill.convertTime(CACurrentMediaTime(), from: nil) - progress * duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        if reduceMotion {
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        }
        fill.add(animation, forKey: Self.fillKey)
    }
}
