import AppKit
import Core
import FileSecurity
import Observability

/// Carries out file actions for the wheel, the shelf, the library and the result list.
@MainActor
final class ActionRunner {
    private let actions: FileActions
    private let folders: FolderAuthorizer
    private let activity: ActivityModel
    private let shelf: ShelfModel
    private let limits: Limits
    var onFailure: (([ActivityModel.Row]) -> Void)?

    init(
        actions: FileActions, folders: FolderAuthorizer, activity: ActivityModel, shelf: ShelfModel,
        limits: Limits
    ) {
        self.actions = actions
        self.folders = folders
        self.activity = activity
        self.shelf = shelf
        self.limits = limits
    }

    func run(_ action: FileAction, _ files: [URL], trace: TraceContext = .root()) {
        guard !files.isEmpty else { return }
        if action == .move {
            return activity.startMove(files, with: actions, trace: trace) { [folders] in try await folders.chooseDestination() }
        }
        Task { [self] in
            let report = await actions.perform(action, on: files, trace: trace) { try await effect(action, files) }
            let failed = report.jobs.compactMap { job -> ActivityModel.Row? in
                guard case .failed = job.result else { return nil }
                return ActivityModel.Row(
                    source: files[job.index], kind: .action(action), trace: trace.traceId, state: .finished(job.result))
            }
            if !failed.isEmpty { onFailure?(failed) }
        }
    }

    private func effect(_ action: FileAction, _ files: [URL]) async throws {
        switch action {
        case .airDrop: try await AirDrop.send(files)
        case .shelf: shelf.add(files)
        case .copy: try copy(files.map { $0 as NSURL })
        case .copyPath: try copy([files.map { $0.path(percentEncoded: false) }.joined(separator: "\n") as NSString])
        case .terminal: try await openTerminal(files)
        case .move: throw CodedError(.internalError) // handled in `run`
        }
    }

    private func copy(_ objects: [any NSPasteboardWriting]) throws {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects(objects) else { throw CodedError(.clipboardWriteFailed) }
    }

    private func openTerminal(_ files: [URL]) async throws {
        let targets = try FileActions.terminalFolders(for: files, limits: limits)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
        else { throw CodedError(.terminalFailed) }
        var grants: [FolderGrant] = []
        defer { for grant in grants { grant.release() } }
        // macOS opens only what this app may read itself. A dropped file does not include its folder.
        for folder in targets where !FileManager.default.isReadableFile(atPath: folder.path) {
            grants.append(try await folders.authorize(folder, for: .terminalMessage))
        }
        do {
            _ = try await NSWorkspace.shared.open(targets, withApplicationAt: terminal, configuration: .init())
        } catch { throw CodedError(.terminalFailed) }
    }
}

/// macOS shows its own window and does the transfer. This app never opens a connection.
/// Closing that window is also reported as shared, so a success only means that the files were handed over.
/// This is why AirDrop does not appear in the history.
@MainActor
private final class AirDrop: NSObject, @MainActor NSSharingServiceDelegate {
    /// The service keeps only a weak reference to its delegate.
    private static var running: Set<AirDrop> = []
    private var continuation: CheckedContinuation<Void, any Error>?

    static func send(_ files: [URL]) async throws {
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: files)
        else { throw CodedError(.airDropFailed) }
        let delegate = AirDrop()
        service.delegate = delegate
        running.insert(delegate)
        defer { running.remove(delegate) }
        NSApp.activate()
        try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            service.perform(withItems: files)
        }
    }

    func sharingService(_ service: NSSharingService, didShareItems items: [Any]) { finish(.success(())) }

    func sharingService(_ service: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        let isCancelled = (error as? CocoaError)?.code == .userCancelled
        finish(.failure(isCancelled ? CancellationError() : CodedError(.airDropFailed)))
    }

    private func finish(_ result: Result<Void, any Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
