import Foundation

/// Choices for the next user-started session. An enabled plugin is not a running session.
public enum AwakeMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case system, display
    public var id: Self { self }
    public static let durationRange = 0...1440
    public static let presets = [0, 15, 30, 60, 120, 240, 480]

    public var title: String {
        switch self {
        case .system: L10n.text("Awake.mode.system")
        case .display: L10n.text("Awake.mode.display")
        }
    }

    public var explanation: String {
        switch self {
        case .system: L10n.text("Awake.help.system")
        case .display: L10n.text("Awake.help.display")
        }
    }

    public static func duration(_ minutes: Int) -> String {
        if minutes == 0 { return L10n.text("Awake.manual") }
        if minutes == 60 { return L10n.text("Awake.oneHour") }
        if minutes.isMultiple(of: 60) { return L10n.format("Awake.hours", minutes / 60) }
        if minutes == 1 { return L10n.text("Awake.oneMinute") }
        return L10n.format("Awake.minutes", minutes)
    }
}
