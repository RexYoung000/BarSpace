import AppKit
import QuartzCore
import SwiftUI
import BarSpaceSystem

/// A transparent panel clips its entire contents through this mask. The permanent
/// model value is invisible. Only the short, compositor-driven animation is opaque.
/// A stalled UI therefore cannot leave an indefinite black model layer after the
/// input worker's independent fail-open timeout. No display-wide setting is changed.
@MainActor final class TimedCover: NSView {
    static let key = "BarSpace.cover.opacity"
    let expiryMask = CALayer()
    private let content: NSHostingView<WipeCountdown>

    init(frame: CGRect, display: WipeDisplay) {
        content = NSHostingView(rootView: WipeCountdown(display: display))
        super.init(frame: frame)
        wantsLayer = true
        content.sizingOptions = []
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        expiryMask.backgroundColor = NSColor.white.cgColor
        expiryMask.opacity = 0
        expiryMask.frame = bounds
        layer?.mask = expiryMask
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @discardableResult
    func renew(until deadline: TimeInterval) -> Bool {
        let remaining = min(WipeDriver.overlayLifetime, deadline - ProcessInfo.processInfo.systemUptime)
        guard let layer, remaining.isFinite, remaining > 0 else {
            expiryMask.removeAnimation(forKey: Self.key)
            return false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if layer.mask !== expiryMask { layer.mask = expiryMask }
        expiryMask.frame = bounds
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [1.0, 1.0, 0.0]
        pulse.keyTimes = [0, 0.999, 1]
        pulse.calculationMode = .discrete
        pulse.beginTime = expiryMask.convertTime(CACurrentMediaTime(), from: nil)
        pulse.duration = remaining
        pulse.isRemovedOnCompletion = true
        expiryMask.add(pulse, forKey: Self.key)
        CATransaction.commit()
        return true
    }
}
