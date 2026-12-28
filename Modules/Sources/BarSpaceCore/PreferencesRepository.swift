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
    public func permitsBackground(active: Bool) -> Bool {
        guard active, hasBackgroundConsent, FileManager.default.fileExists(atPath: url.path) else { return false }
        return (try? load().isEnabled(.network)) == true
    }

    public func load() throws -> Preferences {
        guard FileManager.default.fileExists(atPath: url.path) else { return Preferences() }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber,
              size.intValue <= 1_048_576 else { throw CocoaError(.fileReadCorruptFile) }
        return try PreferencesFile.decode(Data(contentsOf: url))
    }
    public func save(_ value: Preferences) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PreferencesFile(value).data().write(to: url, options: .atomic)
    }
    public func recover(_ value: Preferences) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.copyItem(at: url, to: directory.appendingPathComponent("Preferences-\(UUID().uuidString).backup"))
        }
        try save(value)
    }
}
