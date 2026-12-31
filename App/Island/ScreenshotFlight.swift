import AppKit

/// Work in AppKit screen points, including screens to the left or below the primary one.
struct ScreenshotTrajectory {
    let source: CGRect
    let destination: CGPoint

    func frame(at progress: CGFloat) -> CGRect {
        let t = max(0, min(progress, 1))
        let u = t * t * (3 - 2 * t)
        let dx = destination.x - source.midX, dy = destination.y - source.midY
        let bow = min(68, hypot(dx, dy) * 0.14) * 4 * u * (1 - u)
        let x = source.midX + dx * u + (dx < 0 ? -bow : bow)
        let y = source.midY + dy * u
        let side = min(176, max(source.width, source.height))
        let scale = (side + (min(side, 28) - side) * u) / max(source.width, source.height)
        let w = source.width * scale, h = source.height * scale
        return CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
    }
}

/// Move one thumbnail-sized surface, never a screen-sized transparent overlay.
@MainActor final class ScreenshotFlight: NSObject {
    private let panel: NSPanel
    private let path: ScreenshotTrajectory
    private let thumbnail = CALayer()
    private var link: CADisplayLink?
    private var began: CFTimeInterval = 0
    private var arrival: (() -> Void)?
    private var isCurrent: (() -> Bool)?

    init(image: CGImage, path: ScreenshotTrajectory) {
        self.path = path
        let first = path.frame(at: 0)
        panel = NSPanel(contentRect: first, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.animationBehavior = .none
        panel.collectionBehavior = [.ignoresCycle, .stationary, .fullScreenAuxiliary, .moveToActiveSpace]
        let view = NSView(frame: CGRect(origin: .zero, size: first.size))
        view.wantsLayer = true
        thumbnail.contents = image
        thumbnail.contentsGravity = .resizeAspect
        thumbnail.masksToBounds = true
        thumbnail.cornerRadius = 7
        thumbnail.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
        thumbnail.borderWidth = 1
        thumbnail.frame = view.bounds
        view.layer?.addSublayer(thumbnail)
        panel.contentView = view
    }

    func start(while isCurrent: @escaping () -> Bool, arrived: @escaping () -> Void) {
        self.isCurrent = isCurrent
        arrival = arrived
        panel.orderFrontRegardless()
        let displayLink = panel.displayLink(target: self, selector: #selector(tick(_:)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
        began = CACurrentMediaTime()
        link = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ sender: CADisplayLink) {
        let t = (sender.targetTimestamp - began) / 0.4
        guard t < 1, isCurrent?() == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            let completion = arrival
            stop()
            completion?()
            return
        }
        let rect = path.frame(at: t)
        panel.setFrameOrigin(CGPoint(x: rect.midX - panel.frame.width / 2, y: rect.midY - panel.frame.height / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbnail.setAffineTransform(CGAffineTransform(scaleX: rect.width / thumbnail.bounds.width,
                                                       y: rect.height / thumbnail.bounds.height))
        thumbnail.opacity = Float(min(1, (1 - t) * 8))
        CATransaction.commit()
    }

    func stop() {
        link?.invalidate()
        link = nil
        arrival = nil
        isCurrent = nil
        panel.orderOut(nil)
        thumbnail.contents = nil
    }
}
