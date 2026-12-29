import Foundation

/// The caller chooses the container. An unreadable or newer preference file
/// is never silently replaced by an empty profile.
public struct PreferencesRepository: Sendable {
    public static var local: Self {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ??
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return Self(directory: base.appendingPathComponent("BarSpace", isDirectory: true))
    }
    public let directory: URL
    public var url: URL { directory.appendingPathComponent("Preferences.json") }
    public init(directory: URL) { self.directory = directory }

    private var consent: URL { directory.appendingPathComponent("BackgroundUsage.enabled") }
    public var hasBackgroundConsent: Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: consent.path)
        return attrs?[.type] as? FileAttributeType == .typeRegular &&
            (attrs?[.size] as? NSNumber)?.intValue == 1 && (try? Data(contentsOf: consent)) == Data([1])
    }
    public func authorizeBackground(_ enabled: Bool) throws {
        if enabled {
            try Data([1]).write(to: consent, options: .atomic)
        } else {
            do { try FileManager.default.removeItem(at: consent) }
            catch CocoaError.fileNoSuchFile { return }
        }
    }
    // A stale preferences file alone cannot restart clipboard recording. Removing
    // this marker also works when a full disk prevents replacing the JSON file.
    private var clipboardConsent: URL { directory.appendingPathComponent("Clipboard.enabled") }
    public var hasClipboardConsent: Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: clipboardConsent.path)
        return attrs?[.type] as? FileAttributeType == .typeRegular &&
            (attrs?[.size] as? NSNumber)?.intValue == 1 && (try? Data(contentsOf: clipboardConsent)) == Data([1])
    }

    public func authorizeClipboard(_ enabled: Bool) throws {
        if enabled {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data([1]).write(to: clipboardConsent, options: .atomic)
        } else {
            do { try FileManager.default.removeItem(at: clipboardConsent) }
            catch CocoaError.fileNoSuchFile { }
        }
    }

    public func permitsBackground(active: Bool) -> Bool {
        guard active, hasBackgroundConsent, FileManager.default.fileExists(atPath: url.path) else { return false }
        return (try? load().isEnabled(.network)) == true
    }

    private static let maximumSize = 1_048_576
    private var updateBackup: URL { directory.appendingPathComponent("Preferences-before-update.backup") }

    private func currentData() throws -> Data? {
        let attrs: [FileAttributeKey: Any]
        do { attrs = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
        guard attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber,
              size.uint64Value <= UInt64(Self.maximumSize) else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: url)
        guard data.count == size.intValue else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    public func load() throws -> Preferences {
        guard let data = try currentData() else { return Preferences() }
        return try PreferencesFile.decode(data)
    }

    /// Called after flushing pending edits and before installing an update.
    /// The first launch may not have created any preferences yet.
    public func backupForUpdate() throws {
        guard let data = try currentData() else { return }
        _ = try PreferencesFile.decode(data)
        try data.write(to: updateBackup, options: .atomic)
        guard try Data(contentsOf: updateBackup) == data else { throw CocoaError(.fileWriteUnknown) }
    }

    public func save(_ value: Preferences) throws {
        let file = PreferencesFile(value)
        let data: Data
        if let original = try currentData() {
            data = try file.data(preserving: original)
        } else {
            data = try file.data()
        }
        try write(data)
    }

    private func write(_ data: Data) throws {
        guard data.count <= Self.maximumSize else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
    }

    public func recover(_ value: Preferences) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.copyItem(at: url, to: directory.appendingPathComponent("Preferences-\(UUID().uuidString).backup"))
        }
        // Only explicit recovery may replace an unreadable or unsupported original.
        try write(PreferencesFile(value).data())
    }
}
