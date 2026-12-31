import AppKit
import Clipboard
import Core
import FileSecurity
import Observability
import SwiftUI
import ToolPlan
import Wheel

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate {
    /// Kept until the app quits, so a second copy does not remove files in use.
    private var storageClaim: PrivateStorage.Claim?
    private let environment: AppEnvironment
    private var statusItem: NSStatusItem?
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var logWindow: NSWindow?
    private var failureWindow: NSWindow?
    private var libraryWindow: NSWindow?
    private var passwordWindow: NSWindow?
    /// Each edits its own files, so several may be open.
    private var toolWindows: [NSWindow] = []
    private lazy var shelfWindow = ShelfWindow(ShelfView(
        language: environment.language, model: environment.shelf, preview: environment.preview,
        run: { [weak self] in self?.environment.actions.run($0, $1) },
        openWheel: { [weak self] in self?.openWheel($0, for: $1) },
        dragBegan: { [weak self] in self?.wheel.ownDragBegan() }))
    private let logModel: LogModel
    private lazy var wheel = WheelController(
        language: environment.language, model: environment.wheel, log: environment.log
    ) { [weak self] files, choice, trace in self?.perform(choice, files, trace) }

    init(environment: AppEnvironment) {
        self.environment = environment
        logModel = LogModel(reader: environment.logReader)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        environment.log.emit(.appStarted, .app, trace: nil)
        removeStaleFiles()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = StatusIcon.make(Brand.name)
        statusItem = item
        environment.language.onChange = { [weak self] in self?.applyLanguage() }
        environment.activity.onFailure = { [weak self] in self?.showFailure($0) }
        environment.activity.onPassword = { [weak self] in self?.askPassword($0, isWrong: $1, retry: $2) }
        environment.actions.onFailure = { [weak self] in self?.showFailure($0) }
        environment.shelf.onAdd = { [weak self] in self?.showShelf() }
        environment.preferences.applyAppearance()
        applyLanguage()
        wheel.watchDrags()
        // At login it waits in the menu bar.
        if !Self.wasOpenedAtLogin { showMain() }
    }

    private static var wasOpenedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// The app keeps living in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quit in the Dock only puts the app away. The menus, the system and other apps still end it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Self.isQuitFromDock(NSAppleEventManager.shared().currentAppleEvent) else { return .terminateNow }
        // An open question is answered first.
        if NSApp.modalWindow == nil { moveToMenuBar() }
        return .terminateCancel
    }

    static func isQuitFromDock(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let sender = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value else { return false }
        return isDock(sender)
    }

    static func isDock(_ process: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: process)?.bundleIdentifier == "com.apple.dock"
    }

    /// Running conversions and the shelf go on. The next window brings the Dock icon back.
    private func moveToMenuBar() {
        for window in NSApp.windows where window.isVisible || window.isMiniaturized {
            // A closed panel would leave the conversion waiting for its answer.
            if let panel = window as? NSSavePanel { panel.cancel(nil) } else if window.styleMask.contains(.titled) { window.close() }
        }
        NSApp.setActivationPolicy(.accessory)
    }

    private func showInDock() {
        if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMain() }
        return true
    }

    @objc func showMain() {
        let window = mainWindow ?? makeMainWindow()
        window.title = Brand.title
        mainWindow = window
        present(window)
    }

    @objc func showLog() {
        let window = logWindow ?? makeWindow(LogView(language: environment.language, model: logModel), resizable: true)
        window.title = environment.language.text(.logTitle)
        logWindow = window
        present(window)
        Task { await logModel.open() }
    }

    @objc func showShelf() {
        shelfWindow.title = environment.language.text(.shelfTitle)
        showInDock()
        shelfWindow.show()
    }

    @objc func showLibrary() {
        let window = libraryWindow ?? makeWindow(LibraryView(
            language: environment.language, model: environment.library, preview: environment.preview,
            run: { [weak self] in self?.environment.actions.run($0, $1) },
            reuse: { [weak self] in self?.openWheel(for: [$0]) }), resizable: true)
        window.title = environment.language.text(.libraryTitle)
        libraryWindow = window
        present(window)
    }

    /// The way to the wheels for keyboard and VoiceOver users.
    @objc func chooseFiles() { chooseFiles(for: .convert) }
    @objc func chooseFilesForActions() { chooseFiles(for: .actions) }
    @objc func chooseFilesForTools() { chooseFiles(for: .tools) }

    private func chooseFiles(for kind: WheelKind) {
        showMain()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = kind != .tools
        guard panel.runModal() == .OK else { return }
        openWheel(kind, for: panel.urls)
    }

    private func openWheel(_ kind: WheelKind = .convert, for files: [URL]) {
        guard !files.isEmpty else { return }
        let slices = environment.wheel.slices(kind, for: files, within: .seconds(1), environment.language.text)
        let window = NSApp.keyWindow ?? mainWindow
        wheel.open(kind, slices: slices, over: window) { [weak self] in self?.perform($0, files, $1) }
    }

    private func perform(_ choice: WheelChoice, _ files: [URL], _ trace: TraceContext) {
        switch choice {
        case .convert(let format): convert(files, format, trace)
        case .action(let action):
            environment.actions.run(action, files, trace: trace)
            if action == .move { showProgress() }
        case .tool(.extractArchive): run(.extractArchive, files, nil, trace)
        case .tool(let tool): showTool(tool, files, trace)
        }
    }

    private func run(_ plan: ToolPlan, _ files: [URL], _ password: String?, _ trace: TraceContext) {
        environment.activity.startTool(plan, on: files, with: environment.tools, password: password, trace: trace)
        showProgress()
    }

    func showTool(_ tool: Tool, _ files: [URL], _ trace: TraceContext) {
        let editor = ToolEditor(tool, files: files, preview: environment.preview, runner: environment.tools)
        weak var shown: NSWindow?
        let window = makeWindow(ToolWindow(editor: editor, language: environment.language) { [weak self] plan, files, password in
            self?.run(plan, files, password, trace)
        } close: { shown?.close() }, resizable: true)
        shown = window
        window.title = environment.language.text(tool.title)
        window.subtitle = files.count == 1 ? files[0].lastPathComponent : environment.language.text(.libraryFiles, String(files.count))
        window.delegate = self
        toolWindows.append(window)
        present(window)
    }

    /// The editor, its pictures and its password go away with the window.
    func windowWillClose(_ notification: Notification) {
        toolWindows.removeAll { $0 === notification.object as? NSWindow }
    }

    private func askPassword(_ files: [URL], isWrong: Bool, retry: @escaping (String) -> Void) {
        passwordWindow?.close()
        let window = makeWindow(PasswordPrompt(
            language: environment.language, names: files.map(\.lastPathComponent), isWrong: isWrong, unlock: retry
        ) { [weak self] in
            self?.passwordWindow?.close()
            self?.passwordWindow = nil
        }, resizable: false)
        window.title = environment.language.text(.passwordTitle)
        passwordWindow = window
        present(window)
    }

    /// Reached only when no text field handled the command first. This is the only place that reads the clipboard.
    @objc func paste(_ sender: Any?) {
        guard mainWindow?.isKeyWindow == true else { return }
        do {
            switch try ClipboardReader.read(.general) {
            case .files(let files): openWheel(for: files)
            case .data(let data, let format): try openWheel(for: data, format)
            }
        } catch {
            let code = (error as? CodedError)?.code ?? .internalError
            environment.log.emit(.pasteRejected, .clipboard, trace: nil, fields: LogFields(errorCode: code))
            let alert = NSAlert()
            alert.messageText = environment.language.text(.pasteRejected)
            alert.informativeText = environment.language.text.explanation(code)
            alert.addButton(withTitle: environment.language.text(.failureClose))
            alert.runModal()
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action != #selector(paste(_:)) || mainWindow?.isKeyWindow == true
    }

    private func openWheel(for data: Data, _ format: FileFormat) throws {
        let name = environment.language.text(format == .txt ? .pasteTextName : .pasteImageName)
        let file = try PrivateStorage().stage(data, name: "\(name).\(format.rawValue)")
        let discard: () -> Void = { [weak self] in self?.discard(file) }
        wheel.open(.convert, slices: environment.wheel.slices(ClipboardReader.outputs(for: format)), over: mainWindow, choose: { [weak self] choice, trace in
            Task {
                guard let self, case .convert(let output) = choice else { return }
                do {
                    let folders = self.environment.folders
                    let folder = if let known = folders.pasteFolder { known } else { try await folders.choosePasteFolder() }
                    self.environment.activity.startPasted(file, saveIn: folder, to: output, trace: trace, done: discard)
                } catch {
                    // The user closed the folder panel, or the folder could not be remembered.
                    let code = (error as? CodedError)?.code
                    self.environment.log.emit(.pasteRejected, .clipboard, trace: trace, fields: LogFields(errorCode: code))
                    discard()
                }
            }
        }, dismissed: discard)
    }

    private func discard(_ file: URL) {
        do { try PrivateStorage().discard(file) } catch { environment.log.emit(.staleFilesFailed, .app, trace: nil) }
    }

    private func convert(_ files: [URL], _ format: FileFormat, _ trace: TraceContext) {
        environment.activity.start(files, to: format, trace: trace)
        showProgress()
    }

    private func showProgress() {
        // Shows progress without taking the keyboard from the app the user is working in.
        let window = mainWindow ?? makeMainWindow()
        window.title = Brand.title
        mainWindow = window
        showInDock()
        window.orderFrontRegardless()
    }

    private func showFailure(_ rows: [ActivityModel.Row]) {
        failureWindow?.close()
        let view = FailureView(language: environment.language, rows: rows) { [weak self] trace in
            self?.logModel.search = trace.description
            self?.showLog()
        } close: { [weak self] in self?.failureWindow?.close() }
        let window = makeWindow(view, resizable: false)
        window.title = environment.language.text(.failureTitle)
        failureWindow = window
        present(window)
    }

    private func makeMainWindow() -> NSWindow {
        makeWindow(MainView(
            language: environment.language, activity: environment.activity,
            choose: { [weak self] in self?.chooseFiles() }, open: { [weak self] in self?.openWheel(for: $0) },
            preview: environment.preview, wheel: environment.wheel,
            run: { [weak self] in self?.environment.actions.run($0, $1) },
            showFailure: { [weak self] in self?.showFailure([$0]) }), resizable: true)
    }

    @objc func showSettings() {
        let window = settingsWindow ?? makeWindow(SettingsView(
            language: environment.language, folders: environment.folders, wheel: environment.wheel, library: environment.library,
            preferences: environment.preferences), resizable: false)
        window.title = environment.language.text(.settingsTitle)
        settingsWindow = window
        present(window)
    }

    private func applyLanguage() {
        let text = environment.language.text
        NSApp.mainMenu = MainMenu.make(text, target: self)
        statusItem?.menu = MainMenu.makeStatus(text, target: self)
        statusItem?.button?.toolTip = text(.statusTooltip, Brand.name)
        settingsWindow?.title = text(.settingsTitle)
        logWindow?.title = text(.logTitle)
        libraryWindow?.title = text(.libraryTitle)
        shelfWindow.title = text(.shelfTitle)
        failureWindow?.title = text(.failureTitle)
    }

    private func removeStaleFiles() {
        do {
            let claim = try PrivateStorage().claim()
            storageClaim = claim
            if claim.removed > 0 {
                environment.log.emit(.staleFilesRemoved, .app, trace: nil, fields: LogFields(recordCount: claim.removed))
            }
        } catch {
            environment.log.emit(.staleFilesFailed, .app, trace: nil)
        }
    }

    private func makeWindow(_ content: some View, resizable: Bool) -> NSWindow {
        let host = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: host)
        window.styleMask = resizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable]
        window.isReleasedWhenClosed = false
        // Without a size yet, the window would be centred as a point and then grow off the screen.
        window.setContentSize(host.view.fittingSize)
        window.center()
        return window
    }

    private func present(_ window: NSWindow) {
        showInDock()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
