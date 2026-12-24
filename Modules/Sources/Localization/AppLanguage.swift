import Foundation

public enum AppLanguage: String, Sendable, CaseIterable, Identifiable {
    case english = "en"
    case turkish = "tr"

    /// English whatever the system language is.
    public static let standard = AppLanguage.english

    public var id: String { rawValue }
    public var locale: Locale { Locale(identifier: rawValue) }

    /// Shown in its own language, so it stays readable after a wrong choice.
    public var nativeName: String {
        switch self {
        case .english: "English"
        case .turkish: "Türkçe"
        }
    }
}

public struct LanguagePreference {
    static let key = "interfaceLanguage"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    public var language: AppLanguage {
        defaults.string(forKey: Self.key).flatMap(AppLanguage.init(rawValue:)) ?? .standard
    }

    public func store(_ language: AppLanguage) {
        defaults.set(language.rawValue, forKey: Self.key)
        applyToSystemPanels(language)
    }

    /// Panels owned by macOS read this list when the process starts.
    public func applyToSystemPanels(_ language: AppLanguage) {
        defaults.set([language.rawValue], forKey: "AppleLanguages")
    }
}
