import AppKit
import Core
import FileSecurity
import Observability
import Observation
import ServiceManagement

/// Settings that are not about the language or the wheel.
@MainActor
@Observable
final class PreferencesModel {
    var appearance: AppAppearance {
        didSet {
            store.appearance = appearance
            applyAppearance()
        }
    }
    private(set) var qualities: [FileFormat: Double]
    private(set) var logPolicy: FileLogSink.Policy
    /// The system decides, so its answer is shown and nothing is stored here.
    private(set) var loginStatus = SMAppService.mainApp.status
    private(set) var loginFailed = false
    @ObservationIgnored private let store: AppPreferences
    @ObservationIgnored private let logFile: FileLogSink
    @ObservationIgnored private let log: EventLog

    init(store: AppPreferences, logFile: FileLogSink, log: EventLog) {
        self.store = store
        self.logFile = logFile
        self.log = log
        appearance = store.appearance
        qualities = store.qualities
        logPolicy = store.logPolicy
    }

    func applyAppearance() {
        NSApp.appearance = switch appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    func quality(_ format: FileFormat) -> Double { qualities[format] ?? FormatCatalog.qualities[format] ?? 1 }

    func setQuality(_ value: Double, for format: FileFormat) {
        qualities[format] = value
        store.qualities = qualities
    }

    func resetQualities() {
        qualities = [:]
        store.qualities = [:]
    }

    func setLog(_ policy: FileLogSink.Policy) {
        guard policy != logPolicy else { return }
        logPolicy = policy
        store.logPolicy = policy
        logFile.policy = policy
        // Written with the new settings, so files that are too old go away now.
        log.emit(.logPolicyChanged, .app, trace: nil)
    }

    func refreshLogin() { loginStatus = SMAppService.mainApp.status }

    func setLogin(_ isOn: Bool) {
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginFailed = false
            log.emit(.loginItemChanged, .app, trace: nil)
        } catch {
            loginFailed = true
            log.emit(.loginItemFailed, .app, trace: nil)
        }
        refreshLogin()
    }
}
