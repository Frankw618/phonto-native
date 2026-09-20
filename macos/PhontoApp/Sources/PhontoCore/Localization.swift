import Foundation

/// The application supports exactly two languages, selected once per process.
public enum AppLanguage: String, CaseIterable, Sendable {
    case english = "en-US"
    case simplifiedChinese = "zh-Hans"

    public static func resolve(preferredLanguages: [String]) -> AppLanguage {
        guard let first = preferredLanguages.first, !first.isEmpty else { return .english }
        let language = Locale.Language(identifier: first)
        return language.languageCode?.identifier == "zh" && language.script?.identifier == "Hans"
            ? .simplifiedChinese : .english
    }

    public static var current: AppLanguage {
        resolve(preferredLanguages: UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? [])
    }

    public var locale: Locale { Locale(identifier: rawValue) }

    /// Must run before any Bundle localization lookup, AppStore or UI creation.
    /// Changing the volatile argument domain never writes an application or
    /// global preference. Preserve every unrelated launch argument.
    @discardableResult
    public static func bootstrap(defaults: UserDefaults = .standard) -> AppLanguage {
        let selected = resolve(preferredLanguages: defaults.stringArray(forKey: "AppleLanguages") ?? [])
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleLanguages"] = [selected.rawValue]
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        return selected
    }
}

/// Explicit resource bundles keep SwiftPM tests and the assembled application
/// on the same lookup path. Language injection does not mutate global state.
public enum L10n {
    public static var resourceBundle: Bundle { .module }

    private static func bundle(for language: AppLanguage) -> Bundle {
        guard let url = resourceBundle.url(forResource: language.rawValue, withExtension: "lproj"),
              let bundle = Bundle(url: url) else {
            preconditionFailure("Missing localization resources for \(language.rawValue)")
        }
        return bundle
    }

    public static func text(_ key: String, language: AppLanguage = .current) -> String {
        let fallback = bundle(for: .english).localizedString(forKey: key, value: nil, table: nil)
        return bundle(for: language).localizedString(forKey: key, value: fallback, table: nil)
    }

    public static func format(_ key: String, _ arguments: CVarArg..., language: AppLanguage = .current) -> String {
        String(format: text(key, language: language), locale: language.locale, arguments: arguments)
    }

    public static func plural(_ key: String, _ count: Int, language: AppLanguage = .current) -> String {
        String(format: text(key, language: language), locale: language.locale, arguments: [count])
    }

    /// Named arguments are plain data; never interpret backend prose as a key
    /// or permit external data to become a printf format string.
    public static func detail(key: String?, arguments: [String: String]?, fallback: String?,
                              language: AppLanguage = .current) -> String? {
        guard let key, key.hasPrefix("backend.detail.") else { return fallback }
        let resourceKey = key
        let template = text(resourceKey, language: language)
        guard template != resourceKey else { return fallback }
        // Replace only tokens from the original template, not tokens embedded
        // inside values supplied by the helper.
        let pattern = /\{([a-z_]+)\}/
        var result = ""
        var cursor = template.startIndex
        for match in template.matches(of: pattern) {
            guard let value = arguments?[String(match.output.1)] else { return fallback }
            result += template[cursor..<match.range.lowerBound]
            result += value
            cursor = match.range.upperBound
        }
        result += template[cursor...]
        return result
    }
}
