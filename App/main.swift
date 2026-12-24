import AppKit
import Localization
import Observability

// Before AppKit loads its own texts, so system panels open in the chosen language.
let preference = LanguagePreference(defaults: .standard)
preference.applyToSystemPanels(preference.language)

let application = NSApplication.shared
#if DEBUG
if CommandLine.arguments.contains(SelfCheck.argument) {
    Task { @MainActor in exit(await SelfCheck.run()) }
    application.setActivationPolicy(.prohibited)
    application.run()
}
if let index = CommandLine.arguments.firstIndex(of: "--render-wheel") {
    exit(SelfCheck.renderWheel(Array(CommandLine.arguments.dropFirst(index + 1))))
}
#endif
#if DEBUG
let shownTools = CommandLine.arguments.firstIndex(of: "--show-tool").map { CommandLine.arguments.dropFirst($0 + 1) } ?? []
let delegate = AppDelegate(environment: shownTools.isEmpty ? AppEnvironment() : AppEnvironment(folders: SelfCheck.OwnFolder()))
#else
let delegate = AppDelegate(environment: AppEnvironment())
#endif
application.delegate = delegate
application.setActivationPolicy(.regular)
#if DEBUG
Task { @MainActor in for name in shownTools { await SelfCheck.showTool(name, delegate) } }
#endif
application.run()
