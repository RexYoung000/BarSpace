import AppKit
import BarSpaceCore
import BarSpaceTransfer

/// Hold the current system request only. Both retries and cancellation use this exact
/// request; no second provider is fetched from the source application.
@MainActor struct ShareRequest {
    let items: [NSExtensionItem]
    let pasteboard: NSPasteboard
    let store: () throws -> TransferStore
    let finish: (Error?) -> Void
    let intent: TransferIntent

    init(items: [NSExtensionItem], pasteboard: NSPasteboard,
         store: @escaping () throws -> TransferStore, finish: @escaping (Error?) -> Void) {
        self.items = items
        self.pasteboard = pasteboard
        self.store = store
        self.finish = finish
        intent = TransferIntent(clipboardChange: pasteboard.changeCount)
    }

    static func system(_ context: NSExtensionContext) -> ShareRequest {
        let group = Bundle.main.object(forInfoDictionaryKey: "BarSpaceGroup") as? String ?? ""
        return ShareRequest(items: context.inputItems as? [NSExtensionItem] ?? [],
                            pasteboard: .general, store: { try TransferStore.appGroup(group) }) { error in
            if let error { context.cancelRequest(withError: error) }
            else { context.completeRequest(returningItems: nil, completionHandler: nil) }
        }
    }
}

/// System sharing entry point. No preview, title editor or secondary destination picker.
@objc(BarSpaceShareController)
@MainActor final class ShareViewController: NSViewController {
    private enum Phase { case idle, copying, retry, finished }
    private var phase = Phase.idle
    var request: ShareRequest?
    private var transfer: Task<Void, Never>?
    private var retryButton: NSButton?

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        preferredContentSize = .zero
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        receiveIfReady()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        receiveIfReady()
    }

    private func receiveIfReady() {
        guard phase == .idle else { return }
        if request == nil, let context = extensionContext { request = ShareRequest.system(context) }
        guard let request else { return }
        phase = .copying
        // The system launches this process independently. The shared store
        // still checks the user's opt-out at import and at commit.
        guard PluginID.wechat.manifest.entry(at: .sharing)?.action == .receiveShare else {
            reject(.unavailable)
            return
        }
        guard !request.items.isEmpty else {
            reject(.noItems)
            return
        }
        transfer = Task { @MainActor [weak self] in
            do {
                let store = try request.store()
                try await ShareImport.copy(request.items, store: store, pasteboard: request.pasteboard,
                                           intent: request.intent)
                guard let self, phase == .copying else { return }
                settle(nil)
            } catch {
                guard let self, phase == .copying else { return }
                transfer = nil
                let cause = error as? TransferError ?? .unavailable
                if cause.allowsRetry && request.pasteboard.changeCount == request.intent.clipboardChange
                    && !request.items.isEmpty && !Task.isCancelled {
                    displayRetry(cause)
                } else {
                    reject(cause)
                }
            }
        }
    }

    private func reject(_ cause: TransferError) {
        settle(NSError(domain: "app.barspace.mac.share", code: 1,
                       userInfo: [NSLocalizedDescriptionKey: cause.localizedDescription]))
    }

    private func settle(_ error: Error?) {
        guard phase != .finished else { return }
        phase = .finished
        transfer = nil
        let notify = request?.finish
        request = nil
        notify?(error)
    }

    private func displayRetry(_ cause: TransferError) {
        phase = .retry
        view.subviews.forEach { $0.removeFromSuperview() }
        let title = NSTextField(labelWithString: L10n.text("Transfer.retry.title"))
        title.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let text = NSTextField(wrappingLabelWithString: cause.localizedDescription)
        text.textColor = .secondaryLabelColor
        text.maximumNumberOfLines = 0
        text.font = NSFont.systemFont(ofSize: 12.5)
        let cancel = NSButton(title: L10n.text("Transfer.retry.cancel"), target: self, action: #selector(cancelCopy))
        cancel.keyEquivalent = "\u{1b}"
        let retry = NSButton(title: L10n.text("Transfer.retry.action"), target: self, action: #selector(retryCopy))
        retryButton = retry
        let buttons = NSStackView(views: [cancel, retry])
        buttons.orientation = .horizontal
        let contents = NSStackView(views: [title, text, buttons])
        contents.orientation = .vertical
        contents.spacing = 12
        contents.alignment = .leading
        contents.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contents)
        let size = NSSize(width: 328, height: 152)
        preferredContentSize = size
        view.setFrameSize(size)
        NSLayoutConstraint.activate([
            contents.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            contents.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            contents.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            text.widthAnchor.constraint(equalToConstant: size.width - 40),
        ])
    }

    @objc private func retryCopy() {
        guard phase == .retry, request != nil else { return }
        retryButton?.isEnabled = false
        retryButton?.title = L10n.text("Transfer.retry.inProgress")
        phase = .idle
        receiveIfReady()
    }

    @objc private func cancelCopy() {
        guard phase != .finished else { return }
        transfer?.cancel()
        settle(CocoaError(.userCancelled))
    }

    override func viewWillDisappear() {
        if phase != .finished {
            transfer?.cancel()
            transfer = nil
            request = nil
            phase = .finished
        }
        super.viewWillDisappear()
    }
}
