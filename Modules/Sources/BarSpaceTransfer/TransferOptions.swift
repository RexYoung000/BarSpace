import BarSpaceCore
import Foundation

public struct TransferOptions: Equatable, Sendable, Codable {
    public var enabled: Bool
    public var retentionHours: Int
    public init(enabled: Bool = true, retentionHours: Int = 24) {
        self.enabled = enabled
        self.retentionHours = [1, 24, 72, 168].contains(retentionHours) ? retentionHours : 24
    }
}

public enum TransferError: Error, LocalizedError, Equatable, Sendable {
    case disabled, noItems, unreadable, invalidArchive, unsupported, insufficientSpace, writeFailed
    case unavailable, cancelled, superseded, tooLarge, clipboard, storageBusy, noGroup
    /// Retry is available only while the current request still provides its input.
    /// Never re-open a cancelled, superseded, disabled or corrupt share.
    public var allowsRetry: Bool {
        switch self {
        case .unreadable, .insufficientSpace, .writeFailed, .clipboard, .storageBusy: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .disabled:
            L10n.format("Transfer.error.disabled", PluginCatalog.manifest(.wechat).title, L10n.text("App.name"))
        case .noItems: L10n.text("Transfer.error.noItems")
        case .unreadable: L10n.text("Transfer.error.unreadable")
        case .invalidArchive: L10n.text("Transfer.error.invalidArchive")
        case .unsupported: L10n.text("Transfer.error.unsupported")
        case .insufficientSpace: L10n.text("Transfer.error.insufficientSpace")
        case .writeFailed: L10n.text("Transfer.error.writeFailed")
        case .unavailable: L10n.format("Transfer.error.unavailable", L10n.text("App.name"))
        case .noGroup: L10n.format("Transfer.error.noGroup", L10n.text("App.name"))
        case .cancelled: L10n.text("Transfer.error.cancelled")
        case .superseded: L10n.text("Transfer.error.superseded")
        case .tooLarge: L10n.text("Transfer.error.tooLarge")
        case .clipboard: L10n.text("Transfer.error.clipboard")
        case .storageBusy: L10n.text("Transfer.error.storageBusy")
        }
    }
}
