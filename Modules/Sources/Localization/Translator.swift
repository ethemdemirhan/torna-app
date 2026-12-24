import Foundation
import Observability

/// Looks texts up in one language's table, independent of the process language.
public struct Translator: Sendable {
    public let language: AppLanguage
    private let lookup: @Sendable (String) -> String?

    public init(language: AppLanguage, lookup: @escaping @Sendable (String) -> String?) {
        self.language = language
        self.lookup = lookup
    }

    public init(language: AppLanguage, bundle: Bundle) {
        let path = bundle.path(forResource: language.rawValue, ofType: "lproj")
        self.init(language: language) { key in
            guard let table = path.flatMap(Bundle.init(path:)) else { return nil }
            let text = table.localizedString(forKey: key, value: "", table: nil)
            return text.isEmpty || text == key ? nil : text
        }
    }

    public func callAsFunction(_ key: TextKey) -> String { lookup(key.rawValue) ?? key.rawValue }
    public func callAsFunction(_ key: TextKey, _ argument: String) -> String {
        self(key).replacing("%@", with: argument)
    }
    public func explanation(_ code: ErrorCode) -> String {
        lookup(TextKey.errorKey(code)) ?? code.rawValue
    }
}
