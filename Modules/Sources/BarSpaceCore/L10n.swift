import Foundation

/// Shared by the main app, the share extension and plugin views.
/// The prefix is the strings table. Keys never double as persistence identifiers.
public enum L10n {
    private static let resources: Bundle = {
        // Command-line and share-extension hosts can have a different development
        // language. Resolve from this process's preferred languages, not its host.
        let module = Bundle.module
        let locales = Bundle.preferredLocalizations(from: module.localizations,
                                                    forPreferences: Locale.preferredLanguages)
        for code in locales + ["zh-Hans"] {
            if let url = module.url(forResource: code, withExtension: "lproj"),
               let bundle = Bundle(url: url) { return bundle }
        }
        return module
    }()

    public static func text(_ key: String) -> String {
        string(key, in: resources)
    }

    public static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }

    static func string(_ key: String, in bundle: Bundle) -> String {
        let table = String(key.prefix { $0 != "." })
        return bundle.localizedString(forKey: key, value: nil, table: table)
    }

    /// Resolve a requested language in isolation, without altering AppleLanguages.
    static func string(_ key: String, language: String) -> String? {
        guard let path = Bundle.module.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return nil }
        let result = string(key, in: bundle)
        return result == key ? nil : result
    }
}
