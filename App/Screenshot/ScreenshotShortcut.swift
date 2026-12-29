import BarSpaceCore
import Carbon.HIToolbox
import SwiftUI

struct ScreenshotShortcut: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let key: String

    init?(_ event: NSEvent) {
        let flags = event.modifierFlags
        guard !flags.intersection([.control, .command, .option]).isEmpty,
            let character = event.characters(byApplyingModifiers: [])?.uppercased(),
            character.count == 1, character.first?.isLetter == true || character.first?.isNumber == true
        else { return nil }
        code = UInt32(event.keyCode)
        key = character
        modifiers = UInt32(
            (flags.contains(.command) ? cmdKey : 0) | (flags.contains(.option) ? optionKey : 0)
                | (flags.contains(.control) ? controlKey : 0) | (flags.contains(.shift) ? shiftKey : 0))
    }

    var title: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }

    var systemConflict: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
            let entries = list?.takeRetainedValue() as? [[String: Any]]
        else { return false }
        return entries.contains {
            $0["kHISymbolicHotKeyEnabled"] as? Bool == true && $0["kHISymbolicHotKeyCode"] as? UInt32 == code
                && $0["kHISymbolicHotKeyModifiers"] as? UInt32 == modifiers
        }
    }
}

@MainActor final class ScreenshotHotKey {
    // The app has one capture command. Never leave a raw pointer to an owner
    // in the Carbon dispatcher during application shutdown.
    private static weak var current: ScreenshotHotKey?
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init(_ action: @escaping () -> Void) { self.action = action }

    func register(_ shortcut: ScreenshotShortcut) -> Bool {
        clear()
        guard Self.current == nil, !shortcut.systemConflict,
            shortcut.modifiers & UInt32(cmdKey | optionKey | controlKey) != 0
        else { return false }
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var id = EventHotKeyID()
                guard let event,
                    GetEventParameter(
                        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                        nil, MemoryLayout.size(ofValue: id), nil, &id) == noErr,
                    id.signature == 0x4253_4350, id.id == 1
                else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated { ScreenshotHotKey.current?.action() }
                return noErr
            }, 1, &kind, nil, &handler)
        guard result == noErr,
            RegisterEventHotKey(
                shortcut.code, shortcut.modifiers,
                EventHotKeyID(signature: 0x4253_4350, id: 1), GetApplicationEventTarget(),
                OptionBits(kEventHotKeyExclusive), &reference) == noErr
        else {
            clear()
            return false
        }
        Self.current = self
        return true
    }

    func clear() {
        if Self.current === self { Self.current = nil }
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
        reference = nil
        handler = nil
    }
}

struct ScreenshotSettings: View {
    @Bindable var controller: ScreenshotController
    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(L10n.text("Capture.shortcut"))
                Spacer()
                ShortcutRecorder(controller: controller).frame(width: 153, height: 29)
                Button(L10n.text("Capture.clear")) { controller.assign(nil) }.disabled(controller.shortcut == nil)
            }
            if let issue = controller.issue { Text(issue).foregroundStyle(.orange).font(.caption) }
            Divider()
            SwitchLine(L10n.text("Capture.shelf"), value: $controller.options.toShelf)
        }.padding(.vertical, 8)
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    var controller: ScreenshotController
    @Environment(\.isEnabled) var enabled
    func makeNSView(context: Context) -> RecordButton { RecordButton() }
    func updateNSView(_ button: RecordButton, context: Context) {
        button.controller = controller
        button.isEnabled = enabled
        button.normalTitle = controller.shortcut?.title ?? L10n.text("Capture.set")
        if !button.recording { button.title = button.normalTitle }
    }

    final class RecordButton: NSButton {
        weak var controller: ScreenshotController?
        var normalTitle = ""
        var recording = false
        override var acceptsFirstResponder: Bool { true }

        override func mouseDown(with event: NSEvent) { if isEnabled { begin() } }
        override func performClick(_ sender: Any?) { if isEnabled { begin() } }
        private func begin() {
            guard window?.makeFirstResponder(self) == true else { return }
            recording = true
            title = L10n.text("Capture.record")
            controller?.recording(true)
        }
        override func resignFirstResponder() -> Bool {
            if recording {
                recording = false
                title = normalTitle
                controller?.recording(false)
            }
            return super.resignFirstResponder()
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil && recording { window?.makeFirstResponder(nil) }
            super.viewWillMove(toWindow: newWindow)
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event)
            return true
        }
        override func keyDown(with event: NSEvent) {
            guard recording else {
                super.keyDown(with: event)
                return
            }
            window?.makeFirstResponder(nil)
            if event.keyCode == 53 { return }
            guard let shortcut = ScreenshotShortcut(event) else {
                controller?.issue = L10n.text("Capture.invalid")
                return
            }
            controller?.assign(shortcut)
        }
    }
}
