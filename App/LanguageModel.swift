import Foundation
import Localization
import Observability
import Observation

@MainActor
@Observable
final class LanguageModel {
    private(set) var text: Translator
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let preference: LanguagePreference
    @ObservationIgnored private let log: EventLog

    init(preference: LanguagePreference, log: EventLog) {
        self.preference = preference
        self.log = log
        text = Translator(language: preference.language, bundle: .main)
    }

    var selection: AppLanguage {
        get { text.language }
        set {
            guard newValue != text.language else { return }
            preference.store(newValue)
            text = Translator(language: newValue, bundle: .main)
            log.emit(.languageChanged, .app, trace: nil)
            onChange?()
        }
    }
}
