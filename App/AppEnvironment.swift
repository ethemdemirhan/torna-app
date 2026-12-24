import Core
import FileSecurity
import Foundation
import Localization
import Observability
import ServiceBridge
import ToolPlan
import Wheel

/// Joins Core's protocol to the XPC client, so neither module has to know the other.
struct XPCConversionService: ConversionService {
    let client: ServiceClient
    let limits: Limits

    func convert(
        _ source: FileHandle, from input: FileFormat, to output: FileFormat, password: String?, quality: Double?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConvertedFile {
        let result = try await client.perform(
            .convert, on: source, declared: input, output: output, password: password, quality: quality,
            timeout: .seconds(limits.seconds(for: input, to: output)), progress: progress)
        return ConvertedFile(handle: result.handle, parts: result.parts, notices: result.notices)
    }
}

struct XPCPreviewService: PreviewService {
    let client: ServiceClient

    func preview(_ source: FileHandle, format: FileFormat, password: String?) async throws -> FileHandle {
        try await client.perform(.preview, on: source, declared: format, output: format, password: password).handle
    }

    func pages(_ source: FileHandle, password: String?) async throws -> (handle: FileHandle, parts: [Int64]) {
        let result = try await client.perform(.pages, on: source, declared: .pdf, output: .pdf, password: password)
        return (result.handle, result.parts)
    }
}

struct XPCToolService: ToolService {
    let client: ServiceClient
    let limits: Limits

    func apply(
        _ plan: ToolPlan, on sources: [(handle: FileHandle, format: FileFormat)], to output: FileFormat, password: String?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConvertedFile {
        let result = try await client.perform(
            plan, on: sources, output: output, password: password, timeout: .seconds(limits.toolSeconds), progress: progress)
        return ConvertedFile(handle: result.handle, parts: result.parts, notices: result.notices)
    }
}

/// Long-lived objects, created once.
@MainActor
final class AppEnvironment {
    let log: EventLog
    let language: LanguageModel
    let logReader: LogReader
    let activity: ActivityModel
    let folders: FolderAuthorizer
    let wheel: WheelModel
    let shelf: ShelfModel
    let library: LibraryModel
    let actions: ActionRunner
    let preview: PreviewFile
    let tools: RunTool
    let preferences: PreferencesModel

    /// `folders` is replaced only by the self-check.
    init(extraSinks: [any LogSink] = [], folders: (any FolderAuthorizing)? = nil) {
        let logFolder = URL.libraryDirectory.appending(path: "Logs/Events")
        #if DEBUG
        let level = LogLevel.debug
        #else
        let level = LogLevel.info
        #endif
        let stored = AppPreferences(defaults: .standard)
        let logFile = FileLogSink(folder: logFolder, policy: stored.logPolicy)
        let log = EventLog(
            sinks: [logFile, SystemLogSink(subsystem: Brand.identifier)] + extraSinks,
            minimumLevel: level)
        let limits = Limits()
        let service = Brand.serviceIdentifier
        let client = ServiceClient(
            // An empty requirement would be refused by the system, which is safer than none.
            requirement: PeerRequirement.forPeer(identifier: service) ?? "never",
            timeout: .seconds(limits.serviceSeconds), log: log
        ) { NSXPCConnection(serviceName: service) }
        self.log = log
        logReader = LogReader(folder: logFolder)
        let language = LanguageModel(preference: LanguagePreference(defaults: .standard), log: log)
        self.language = language
        let authorizer = FolderAuthorizer(defaults: .standard, language: language)
        self.folders = authorizer
        tools = RunTool(
            service: XPCToolService(client: client, limits: limits), folders: folders ?? authorizer, log: log, limits: limits)
        activity = ActivityModel(convert: ConvertFiles(
            service: XPCConversionService(client: client, limits: limits),
            folders: folders ?? authorizer,
            log: log, limits: limits))
        wheel = WheelModel(preferences: WheelPreferences(defaults: .standard), limits: limits)
        let shelf = ShelfModel()
        self.shelf = shelf
        let library = LibraryModel(store: LibraryStore(
            folder: URL.applicationSupportDirectory.appending(path: "Library"), defaults: .standard, log: log))
        self.library = library
        preview = PreviewFile(service: XPCPreviewService(client: client), log: log, limits: limits)
        actions = ActionRunner(
            actions: FileActions(folders: MoveAuthorizer(folders: authorizer), log: log, limits: limits),
            folders: authorizer, activity: activity, shelf: shelf, limits: limits)
        let preferences = PreferencesModel(store: stored, logFile: logFile, log: log)
        self.preferences = preferences
        activity.outputFolder = { authorizer.outputFolder }
        activity.quality = { preferences.quality($0) }
        activity.onRecord = { library.add($0) }
        activity.onResult = { shelf.addResult($0, of: $1) }
        activity.onMove = { shelf.replace($0, with: $1) }
    }
}
