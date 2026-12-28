import AppKit
import SwiftUI
import Observation
import BarSpaceCore
import BarSpaceSystem

@MainActor final class WipeController {
    private let model: AppModel
    private var driver: WipeDriver?
    private var overlays: [NSPanel] = []
    private var cursor: WipeCursor?
    private var display = WipeDisplay()
    private var lifecycle = WipeLifecycle()
    var isRunning: Bool { lifecycle.busy }
    private var quietStop = false
    var didEnd: ((_ returnToPicker: Bool) -> Void)?
    var didStart: (() -> Void)?

    init(_ model: AppModel) { self.model = model }

    func start(_ duration: WipeDuration) {
        guard !isRunning && model.prefs.isEnabled(.wipe) else { return }
        model.checkWipePermissions()
        guard !model.testing else {
            model.wipeMessage = L10n.text("UI.wipe.isolated")
            return
        }
        guard model.permissions.ready else {
            model.wipeMessage = model.permissions.explanation
            return
        }
        model.wipeMessage = nil
        guard let attempt = lifecycle.begin() else { return }
        quietStop = false
        display = WipeDisplay()
        let pointer = WipeCursor { NSCursor.setHiddenUntilMouseMoves($0) }
        cursor = pointer
        let worker = WipeDriver(duration, cursor: pointer) { [weak self] update in
            guard let self, self.lifecycle.owner == attempt else { return }
            switch update {
            case let .progress(seconds, pressedAt, deadline):
                guard self.lifecycle.acceptProgress(attempt) else { return }
                self.display.seconds = seconds
                self.display.pressedAt = pressedAt
                if self.overlays.isEmpty { self.cover(until: deadline) }
                else { self.renew(until: deadline) }
            case .finished(let reason):
                self.release(attempt, reason: reason)
            }
        }
        driver = worker
        worker.start()
    }

    private func cover(until deadline: TimeInterval) {
        guard !NSScreen.screens.isEmpty else { end(.interrupted); return }
        didStart?()
        for screen in NSScreen.screens {
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
            panel.title = L10n.format("UI.window.title", L10n.text("App.name"), PluginID.wipe.title)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let content = TimedCover(frame: NSRect(origin: .zero, size: screen.frame.size), display: display)
            panel.contentView = content
            panel.setFrame(screen.frame, display: true)
            guard content.renew(until: deadline) else {
                panel.close()
                end(.interrupted)
                return
            }
            panel.orderFrontRegardless()
            overlays.append(panel)
        }
        cursor?.coverDidAppear()
    }

    private func renew(until deadline: TimeInterval) {
        for overlay in overlays {
            guard let content = overlay.contentView as? TimedCover, content.renew(until: deadline) else {
                end(.interrupted)
                return
            }
        }
    }

    func end(_ reason: WipeSession.Exit) {
        if reason == .quit || reason == .sleep { removeCovers() }
        if isRunning && (reason == .sleep || reason == .quit) { quietStop = true }
        guard lifecycle.requestStop() else { return }
        driver?.end(reason)
        // The driver releases its Mach port before delivery of .finished.
        // While stopping, reject new attempts and keep the overlay state tied to that run.
    }

    private func removeCovers() {
        overlays.forEach { $0.orderOut(nil); $0.close() }
        overlays.removeAll()
        cursor?.restore()
        cursor = nil
    }

    #if BARSPACE_NATIVE_TESTS
    /// No driver, event source, cursor change or window. Exercise the same stop
    /// and release delivery when a sleep notification overtakes an earlier stop.
    func beginInertSession(cursor: WipeCursor? = nil) -> ((WipeSession.Exit) -> Void)? {
        guard model.testing, driver == nil, let id = lifecycle.begin() else { return nil }
        quietStop = false
        self.cursor = cursor
        cursor?.coverDidAppear()
        return { [weak self] reason in self?.release(id, reason: reason) }
    }
    #endif

    private func release(_ attempt: UUID, reason: WipeSession.Exit) {
        guard lifecycle.didRelease(attempt) else { return }
        let cause = driver?.interruption?.explanation
        driver = nil
        removeCovers()
        switch reason {
        case .unavailable:
            model.wipeMessage = L10n.format("UI.wipe.failed", cause ?? L10n.text("UI.wipe.incomplete"))
        case .interrupted:
            model.wipeMessage = L10n.format("UI.wipe.stopped", cause ?? L10n.text("UI.wipe.interruption"))
        default: model.wipeMessage = nil
        }
        // The host must refresh suppression after every acknowledgement, even
        // if a sleep is already over. Returning to the picker is a separate action.
        let returnToPicker = !quietStop && reason != .quit && reason != .sleep
        quietStop = false
        didEnd?(returnToPicker)
    }
}

@MainActor @Observable final class WipeDisplay {
    var seconds = 60
    var pressedAt: TimeInterval?
}

/// Only this small region redraws on display frames, and only while Esc is held.
/// The worker owns the deadline. A delayed frame cannot shorten the hold.
private struct EscapeProgress: View {
    let pressedAt: TimeInterval?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : nil, paused: pressedAt == nil)) { _ in
            let fraction = WipeSession.holdFraction(pressedAt: pressedAt, now: ProcessInfo.processInfo.systemUptime)
            Capsule().fill(.white.opacity(0.16))
                .overlay {
                    Rectangle().fill(.white).scaleEffect(x: fraction, y: 1, anchor: .leading)
                }
                .clipShape(Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.text("UI.wipe.exitProgress"))
                .accessibilityValue("\(Int(100 * fraction))%")
        }
        .frame(width: 136, height: 3)
        .transaction { $0.animation = nil }
    }
}

struct WipeCountdown: View {
    let display: WipeDisplay
    var body: some View {
        VStack(spacing: 20) {
            Text(String(format: "%02d:%02d", display.seconds / 60, display.seconds % 60))
                .font(.system(size: 56, weight: .medium, design: .rounded)).monospacedDigit()
                .accessibilityLabel(L10n.format("UI.wipe.remaining", display.seconds))
            VStack(spacing: 13) {
                HStack(spacing: 7) {
                    Text(L10n.text("UI.wipe.hold"))
                    Text(L10n.text("UI.wipe.escapeKey"))
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(0.48)))
                    Text(L10n.text("UI.wipe.exit"))
                }
                EscapeProgress(pressedAt: display.pressedAt)
            }
            .font(.system(size: 15)).foregroundStyle(.white.opacity(0.76))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black).ignoresSafeArea()
    }
}
