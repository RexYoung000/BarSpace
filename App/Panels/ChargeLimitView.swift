import SwiftUI
import BarSpaceCore

/// A slider may be dragging without owning keyboard focus. Observe only its
/// containing window so another window's resign event cannot cancel this edit.
@MainActor final class ChargeWindowProbe: NSView {
    var interrupted: (() -> Void)?
    private static let names = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                                NSWindow.willMiniaturizeNotification]
    private weak var watched: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard let window else { return }
        watched = window
        for name in Self.names {
            NotificationCenter.default.addObserver(self, selector: #selector(cancel), name: name, object: window)
        }
    }

    func detach() {
        guard let watched else { return }
        for name in Self.names {
            NotificationCenter.default.removeObserver(self, name: name, object: watched)
        }
        self.watched = nil
    }

    @objc private func cancel() { interrupted?() }
}

private struct ChargeWindowEvents: NSViewRepresentable {
    var interrupted: () -> Void
    func makeNSView(context: Context) -> ChargeWindowProbe { ChargeWindowProbe(frame: .zero) }
    func updateNSView(_ view: ChargeWindowProbe, context: Context) { view.interrupted = interrupted }
    static func dismantleNSView(_ view: ChargeWindowProbe, coordinator: ()) {
        view.detach()
        view.interrupted = nil
    }
}

struct ChargeLimitView: View {
    let model: AppModel
    @State private var draft = ChargeDraft()
    @State private var cancelled = false
    @FocusState private var focused: Bool

    var body: some View {
        controls
            .background { ChargeWindowEvents { cancel() }.frame(width: 0, height: 0).allowsHitTesting(false) }
            .onExitCommand(perform: exitAction)
            .onChange(of: focused) { _, active in if !active && draft.active { cancel() } }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in cancel() }
            .onDisappear { cancel() }
    }

    private var exitAction: (() -> Void)? {
        guard draft.active else { return nil }
        return { cancel() }
    }

    private var controls: some View {
        let state = model.readings.battery.charge
        let steps = draft.active ? draft.options : state.supported
        let actual = state.value
        let initial = actual.flatMap { steps.firstIndex(of: $0) }
        let current = draft.value ?? actual
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Label(Field.limit.title, systemImage: "battery.100percent")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                if draft.active {
                    Text(L10n.text("UI.charge.preview")).font(.caption).foregroundStyle(.secondary)
                } else if model.busyCharging {
                    ProgressView().controlSize(.mini)
                    Text(L10n.text("UI.charge.confirming")).font(.caption).foregroundStyle(.secondary)
                }
                if let current {
                    Text(current == 100 ? L10n.format("UI.charge.noLimit", current) : "\(current)%")
                        .font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(draft.active ? Color.accentColor : .primary)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            if (state.writable && initial != nil || draft.active) && steps.count >= 2 {
                VStack(spacing: 2) {
                    Slider(value: Binding(get: { Double(draft.index ?? initial ?? 0) }, set: { value in
                        guard !cancelled, !draft.keyboardActive else { return }
                        draft.begin(state)
                        draft.move(to: value)
                    }), in: 0...Double(steps.count - 1), step: 1, onEditingChanged: { editing in
                        if editing {
                            if draft.keyboardActive { draft.cancel() }
                            cancelled = false
                            draft.begin(state)
                        } else if !draft.keyboardActive { finish() }
                    })
                    .disabled(model.busyCharging)
                    .focused($focused)
                    .onKeyPress(phases: [.down, .repeat, .up]) { key in
                        if key.key == .escape && draft.active { cancel(); return .handled }
                        let arrow: ChargeDraft.Arrow
                        switch key.key {
                        case .rightArrow: arrow = .right
                        case .upArrow: arrow = .up
                        case .leftArrow: arrow = .left
                        case .downArrow: arrow = .down
                        default: return .ignored
                        }
                        guard key.modifiers.intersection([.command, .control, .option]).isEmpty else {
                            if draft.keyboardActive { cancel(); return .handled }
                            return .ignored
                        }
                        if key.phase == .up {
                            if let submission = draft.release(arrow) {
                                model.commitLimit(submission.target, expected: submission.expected)
                            }
                        } else if !model.busyCharging {
                            draft.press(arrow, repeating: key.phase.contains(.repeat), in: state)
                        }
                        return .handled
                    }
                    .accessibilityLabel(L10n.text("UI.charge.systemLimit"))
                    .accessibilityValue(current.map { "\($0)%" } ?? L10n.text("UI.charge.unreadable"))
                    .accessibilityAdjustableAction { direction in
                        guard !model.busyCharging, !draft.active else { return }
                        cancelled = false
                        draft.begin(state)
                        switch direction {
                        case .increment: draft.step(1)
                        case .decrement: draft.step(-1)
                        @unknown default: cancel(); return
                        }
                        finish()
                    }
                    HStack(spacing: 0) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                            if i > 0 { Spacer(minLength: 0) }
                            Text("\(step)%").foregroundStyle(step == current ? Color.primary : .caption)
                        }
                    }.font(.system(size: 10.5)).monospacedDigit().accessibilityHidden(true)
                }
            } else if let error = state.error {
                Hint(error, icon: "info.circle")
            } else {
                Hint(L10n.text("UI.charge.reading"))
            }
            if let error = model.chargeError {
                Hint(error, icon: "exclamationmark.triangle", warning: true)
            }
        }
    }

    private func finish() {
        defer { cancelled = false }
        guard !cancelled, let submission = draft.finish() else { return }
        model.commitLimit(submission.target, expected: submission.expected)
    }

    private func cancel() {
        if draft.active && !draft.keyboardActive { cancelled = true }
        draft.cancel()
    }
}
