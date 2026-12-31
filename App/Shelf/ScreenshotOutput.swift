import AppKit

/// Host boundary for a compiled-in native plugin. Pass only a flattened, confirmed PNG.
enum ScreenshotReceipt: Equatable, Sendable {
    case copied
    case recorded
    case saved
    case copiedWithWarning(String)
}

// Tied to a particular shelf. Clearing or stopping history invalidates the generation.
struct ScreenshotConfirmation: Equatable, Sendable {
    let owner: ObjectIdentifier
    let revision: Int
}

// Keep the original revisions through encoding, handoff and staging. No clipboard contents.
struct ScreenshotSubmission: Sendable {
    let clipboardRevision: Int
    let storage: ScreenshotConfirmation?
    let feedbackID: UUID
    let origin: ScreenshotOrigin?
}

@MainActor protocol ScreenshotOutput: AnyObject {
    /// Call synchronously before freezing the next display, even for a copy-only capture.
    func dismissScreenshotFeedback()
    func publishScreenshot(png: Data, saveToShelf: Bool) async throws -> ScreenshotReceipt
    func deliverScreenshot(png: Data, saveToShelf: Bool, submission: ScreenshotSubmission?) async throws -> ScreenshotDelivery
}

/// An older sink still owns no feedback. The plugin keeps its normal success or warning toast.
extension ScreenshotOutput {
    func dismissScreenshotFeedback() {}

    func deliverScreenshot(png: Data, saveToShelf: Bool, submission: ScreenshotSubmission?) async throws -> ScreenshotDelivery {
        let receipt = try await publishScreenshot(png: png, saveToShelf: saveToShelf)
        return ScreenshotDelivery(receipt: receipt, feedbackHandled: false)
    }
}

struct ScreenshotDelivery: Sendable {
    let receipt: ScreenshotReceipt
    let feedbackHandled: Bool
}

/// Snapshot only the geometry, before closing a possibly flipped overlay. Never encode or log it.
struct ScreenshotOrigin: Sendable {
    let rect: CGRect
    let screenFrame: CGRect
    let displayID: CGDirectDisplayID

    @MainActor init?(selection: CGRect, in view: NSView) {
        guard let window = view.window, let screen = window.screen, view.bounds.contains(selection),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let converted = window.convertToScreen(view.convert(selection, to: nil))
        self.init(rect: converted, screenFrame: screen.frame, displayID: id.uint32Value)
    }

    init?(rect: CGRect, screenFrame: CGRect, displayID: CGDirectDisplayID) {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0, screenFrame.contains(rect) else { return nil }
        self.rect = rect
        self.screenFrame = screenFrame
        self.displayID = displayID
    }

    @MainActor func matches(_ screen: NSScreen) -> Bool {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return id?.uint32Value == displayID && screen.frame == screenFrame
    }
}
