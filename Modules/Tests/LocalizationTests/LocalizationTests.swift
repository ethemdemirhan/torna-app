import Foundation
import Observability
import Testing
@testable import Localization

private struct Catalog: Decodable {
    struct Entry: Decodable { let localizations: [String: Localization] }
    struct Localization: Decodable { let stringUnit: Unit }
    struct Unit: Decodable { let state: String; let value: String }
    let sourceLanguage: String
    let strings: [String: Entry]

    static func load() throws -> Catalog {
        let url = URL(filePath: #filePath).appending(path: "../../../../App/Localizable.xcstrings").standardizedFileURL
        return try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
    }
}

@Suite struct CatalogTests {
    private let expected = Set(TextKey.allCases.map(\.rawValue) + ErrorCode.allCases.map(TextKey.errorKey))

    @Test func catalogHasExactlyTheKnownKeys() throws {
        let catalog = try Catalog.load()
        #expect(catalog.sourceLanguage == "en")
        #expect(expected.subtracting(catalog.strings.keys).isEmpty, "missing from the catalog")
        #expect(Set(catalog.strings.keys).subtracting(expected).isEmpty, "unused in the catalog")
    }

    @Test(arguments: AppLanguage.allCases) func everyKeyIsTranslated(_ language: AppLanguage) throws {
        for (key, entry) in try Catalog.load().strings {
            let unit = entry.localizations[language.rawValue]?.stringUnit
            #expect(unit?.state == "translated", "\(key) in \(language.rawValue)")
            #expect(unit?.value.isEmpty == false, "\(key) in \(language.rawValue)")
        }
    }

    @Test func placeholdersMatch() throws {
        for (key, entry) in try Catalog.load().strings {
            let counts = Set(entry.localizations.values.map { $0.stringUnit.value.split(separator: "%@", omittingEmptySubsequences: false).count })
            #expect(counts.count == 1, "\(key)")
        }
    }
}

@Suite struct LanguageTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func englishIsTheDefaultEvenOnATurkishSystem() throws {
        try withDefaults { defaults in
            defaults.set(["tr-TR"], forKey: "AppleLanguages")
            #expect(LanguagePreference(defaults: defaults).language == .english)
        }
    }

    @Test func choiceIsRemembered() throws {
        try withDefaults { defaults in
            LanguagePreference(defaults: defaults).store(.turkish)
            #expect(LanguagePreference(defaults: defaults).language == .turkish)
            #expect(defaults.stringArray(forKey: "AppleLanguages") == ["tr"])
        }
    }

    @Test func unknownStoredValueFallsBackToEnglish() throws {
        try withDefaults { defaults in
            defaults.set("xx", forKey: LanguagePreference.key)
            #expect(LanguagePreference(defaults: defaults).language == .english)
        }
    }

    @Test func translatorInsertsArgumentLiterally() {
        let translator = Translator(language: .turkish) { $0 == "menu.quit" ? "%@ Çık" : nil }
        #expect(translator(.menuQuit, "A%@d") == "A%@d Çık")
        #expect(translator.explanation(.diskFull) == "DISK_FULL")
    }

    @Test func extensionsIgnoreTurkishCasing() {
        #expect(FileFormat(fileExtension: "TIFF") == .tiff)
        #expect(FileFormat(fileExtension: "AIF") == .aiff)
        #expect(FileFormat(fileExtension: "TİFF") == nil)
    }
}
