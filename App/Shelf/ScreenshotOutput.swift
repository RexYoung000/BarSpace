import Foundation

/// Host boundary for a compiled-in native plugin. Pass only a flattened, confirmed PNG.
enum ScreenshotReceipt: Equatable, Sendable {
    case copied
    case recorded
    case saved
    case copiedWithWarning(String)
}

@MainActor protocol ScreenshotOutput: AnyObject {
    func publishScreenshot(png: Data, saveToShelf: Bool) async throws -> ScreenshotReceipt
}
