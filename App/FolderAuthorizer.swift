import AppKit
import Core
import FileSecurity
import Localization
import Observability

/// Asks for a folder once and remembers the answer. Dropping a file gives no access to its folder.
@MainActor
final class FolderAuthorizer: FolderAuthorizing {
    private let store: FolderStore
    private let pasteStore: FolderStore
    private let outputStore: FolderStore
    private let language: LanguageModel

    init(defaults: UserDefaults, language: LanguageModel) {
        store = FolderStore(defaults: defaults)
        pasteStore = FolderStore(defaults: defaults, key: FolderStore.pasteKey)
        outputStore = FolderStore(defaults: defaults, key: FolderStore.outputKey)
        self.language = language
    }

    @MainActor func authorize(_ folder: URL) async throws -> FolderGrant { try await authorize(folder, for: .folderMessage) }

    /// `reason` tells the user what the permission is needed for.
    func authorize(_ folder: URL, for reason: TextKey) async throws -> FolderGrant {
        if let known = store.grant(covering: folder), let grant = open(known) { return grant }
        let chosen = try await ask(language.text(reason, Brand.name), startingAt: folder)
        // Another folder would not allow writing next to the source.
        guard FolderStore.covers(chosen, folder) else { throw CodedError(.outputFolderDenied) }
        do { try store.remember(chosen) } catch { throw CodedError(.outputFolderDenied) }
        // The panel's own permission lasts until the app quits.
        return FolderGrant()
    }

    var pasteFolder: URL? { pasteStore.latest }

    /// Nil when results go next to their originals. A missing disk also ends there, and the list shows where the result is.
    var outputFolder: URL? { outputStore.latest }

    func chooseOutputFolder() async throws {
        let chosen = try await ask(language.text(.outputFolderMessage), prompt: .folderChoose, startingAt: outputFolder)
        do {
            try outputStore.remember(chosen)
            try store.remember(chosen)
        } catch { throw CodedError(.outputFolderDenied) }
    }

    func resetOutputFolder() { outputStore.forget() }

    /// Pasted content has no folder of its own, so the user chooses one the first time.
    @discardableResult
    func choosePasteFolder() async throws -> URL {
        let chosen = try await ask(language.text(.pasteFolderMessage), prompt: .folderChoose, startingAt: pasteFolder)
        do {
            try pasteStore.remember(chosen)
            try store.remember(chosen)
        } catch { throw CodedError(.outputFolderDenied) }
        return chosen
    }

    /// Asked for every move and not remembered.
    func chooseDestination() async throws -> URL {
        try await ask(language.text(.moveMessage), prompt: .moveChoose, startingAt: nil)
    }

    static func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        // macOS may refuse to activate this app after a drop. The list that opens then would cover the question.
        panel.level = .modalPanel
        return panel
    }

    private func ask(_ message: String, prompt: TextKey = .folderAllow, startingAt folder: URL?) async throws -> URL {
        let panel = Self.makePanel()
        panel.directoryURL = folder
        panel.message = message
        panel.prompt = language.text(prompt)
        NSApp.activate()
        let answer = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
            // Without an active app the panel would open behind the windows of the app the files came from.
            panel.orderFrontRegardless()
        }
        guard answer == .OK, let chosen = panel.url else { throw CancellationError() }
        return chosen
    }

    private func open(_ folder: URL) -> FolderGrant? {
        guard folder.startAccessingSecurityScopedResource() else { return nil }
        return FolderGrant { folder.stopAccessingSecurityScopedResource() }
    }
}

/// The same permissions, asked for with the reason that fits a move.
struct MoveAuthorizer: FolderAuthorizing {
    let folders: FolderAuthorizer
    func authorize(_ folder: URL) async throws -> FolderGrant { try await folders.authorize(folder, for: .moveSourceMessage) }
}
