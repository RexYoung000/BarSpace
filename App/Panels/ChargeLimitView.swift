import SwiftUI
import BarSpaceCore

/// A pointer may be dragging without owning keyboard focus. Observe only its
/// containing window so another window's resign event cannot cancel this edit.
@MainActor final class ChargeWindowProbe: NSView {
    enum Phase { case began, moved, ended }
    var pointer: ((Phase, CGFloat) -> Void)?
    var interrupted: (() -> Void)?

    // A new edit can only start on mouseDown. A late drag or mouseUp
    // after Esc, a window change or sleep must not recreate the draft.
    private func send(_ phase: Phase, _ event: NSEvent) {
        guard bounds.width > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x
        pointer?(phase, (x - bounds.minX) / bounds.width)
    }
    override func mouseDown(with event: NSEvent) { send(.began, event) }
    override func mouseDragged(with event: NSEvent) { send(.moved, event) }
    override func mouseUp(with event: NSEvent) { send(.ended, event) }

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
    var pointer: (ChargeWindowProbe.Phase, CGFloat) -> Void
    var interrupted: () -> Void
    func makeNSView(context: Context) -> ChargeWindowProbe { ChargeWindowProbe(frame: .zero) }
    func updateNSView(_ view: ChargeWindowProbe, context: Context) {
        view.interrupted = interrupted
        view.pointer = pointer
    }
    static func dismantleNSView(_ view: ChargeWindowProbe, coordinator: ()) {
        view.detach()
        view.interrupted = nil
        view.pointer = nil
    }
}

struct ChargeLimitView: View {
    let model: AppModel

    var body: some View {
        ChargeControls(model: model, state: model.readings.battery.charge)
    }
}

// Unrelated samples need not rebuild the charge editor. Keep the live model
// for busy/error updates and for validation at the time of each pointer event.
private struct ChargeControls: View {
    let model: AppModel
    let state: ChargeLimitState
    @State private var draft = ChargeDraft()
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: Bool

    var body: some View {
        controls
            .onChange(of: model.busyCharging) { _, busy in if busy { cancel() } }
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
                HStack(spacing: 0) {
                    ForEach(steps, id: \.self) { step in
                        let selected = step == current
                        Text(verbatim: String(step))
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(selected ? Color(red: 0.04, green: 0.31, blue: 0.71) : .primary)
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .background {
                                if selected {
                                    Capsule().fill(.white)
                                        .shadow(color: .black.opacity(0.16), radius: 1.5, y: 1)
                                }
                            }
                    }
                }
                .padding(2)
                .background(scheme == .dark ? Color.black.opacity(0.32) : Color.primary.opacity(0.075), in: Capsule())
                .overlay { ChargeWindowEvents(pointer: point, interrupted: cancel) }
                .contentShape(Capsule())
                .opacity(model.busyCharging ? 0.65 : 1)
                .focusable()
                .accessibilityElement(children: .ignore)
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
                .accessibilityIdentifier("BarSpace.ChargeLimit")
                .accessibilityLabel(L10n.text("UI.charge.systemLimit"))
                .accessibilityValue(current.map { "\($0)%" } ?? L10n.text("UI.charge.unreadable"))
                .accessibilityAdjustableAction { direction in
                    guard !model.busyCharging, !draft.active else { return }
                    draft.begin(state)
                    switch direction {
                    case .increment: draft.step(1)
                    case .decrement: draft.step(-1)
                    @unknown default: cancel(); return
                    }
                    finish()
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

    private func point(_ phase: ChargeWindowProbe.Phase, _ fraction: CGFloat) {
        guard !model.busyCharging else { cancel(); return }
        if phase == .began { focused = true }
        if let edit = draft.track(phase, fraction: fraction, state: model.readings.battery.charge) {
            model.commitLimit(edit.target, expected: edit.expected)
        }
    }

    private func finish() {
        guard !model.busyCharging, let submission = draft.finish() else { return }
        model.commitLimit(submission.target, expected: submission.expected)
    }

    private func cancel() { draft.cancel() }
}

extension ChargeDraft {
    mutating func track(_ phase: ChargeWindowProbe.Phase, fraction: CGFloat,
                        state: ChargeLimitState) -> Submission? {
        if phase == .began {
            cancel()
            begin(state)
        }
        guard active, !keyboardActive else { return nil }
        guard fraction.isFinite, state.writable, state.value == original,
              state.supported == options else { cancel(); return nil }
        let target = min(options.count - 1, Int(min(1, max(0, fraction)) * CGFloat(options.count)))
        move(to: Double(target))
        return phase == .ended ? finish() : nil
    }
}
