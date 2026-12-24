import FileSecurity
import Foundation
import Observability
import ToolPlan

/// Implemented by the XPC client in the app and by fakes in tests.
public protocol ToolService: Sendable {
    func apply(
        _ plan: ToolPlan, on sources: [(handle: FileHandle, format: FileFormat)], to output: FileFormat, password: String?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConvertedFile
}

/// Applies a tool to files. Results are new files next to the source, originals stay untouched.
public struct RunTool: Sendable {
    private let service: any ToolService
    private let folders: any FolderAuthorizing
    private let log: EventLog
    private let limits: Limits

    public init(service: any ToolService, folders: any FolderAuthorizing, log: EventLog, limits: Limits = Limits()) {
        self.service = service
        self.folders = folders
        self.log = log
        self.limits = limits
    }

    /// Number of results: one for tools that join files, otherwise one per file.
    public static func jobCount(_ plan: ToolPlan, files: Int) -> Int { plan.joinsFiles ? min(files, 1) : files }

    @concurrent
    public func run(
        _ plan: ToolPlan, on files: [URL], saveIn chosen: URL? = nil, password: String? = nil, trace: TraceContext = .root(),
        update: @escaping @Sendable (JobUpdate) async -> Void = { _ in }
    ) async -> OperationReport {
        let start = ContinuousClock.now
        return await TraceContext.$current.withValue(trace) {
            let groups = plan.joinsFiles ? [files].filter { !$0.isEmpty } : files.map { [$0] }
            log.emit(.operationStarted, .jobRunner, fields: LogFields(jobCount: groups.count))
            // The first file decides where a joined result goes.
            let grants = await FolderGrants(groups.prefix(limits.filesPerOperation).compactMap(\.first).map { chosen ?? Self.folder($0) }, folders: folders, log: log)
            var jobs: [JobReport] = []
            for (index, group) in groups.enumerated() {
                guard let job = JobID(index + 1), let first = group.first else { break }
                await update(.started(index: index))
                let format = FileFormat(fileExtension: first.pathExtension)
                let output = format.map { ToolCatalog.output(for: plan.tool, from: $0) }
                let (result, summary) = await JobRunner(log: log).run(.tool(plan.tool), job: job, inputFormat: format, outputFormat: output) {
                    guard index < limits.filesPerOperation else { throw CodedError(.inputTooManyFiles) }
                    guard let output, let grant = grants[chosen ?? Self.folder(first)] else { throw CodedError(.inputTypeUnsupported) }
                    _ = try grant.get()
                    let sources = try await open(group, for: plan)
                    let made = try await log.forwardingProgress(of: index, to: update) { progress in
                        try await service.apply(plan, on: sources.map { ($0.file.handle, $0.format) }, to: output, password: password, progress: progress)
                    }
                    let placement = try await log.span(.outputCommit, .fileCommit) {
                        try commit(made, plan, first, in: chosen ?? Self.folder(first), output, isQuarantined: sources.contains { $0.file.isQuarantined })
                    }
                    return JobSummary(
                        output: placement.url, notices: made.notices,
                        inputBytes: sources.reduce(0) { $0 + $1.file.byteCount }, outputBytes: placement.byteCount)
                }
                let report = JobReport(index: index, result: result, output: summary?.output, notices: summary?.notices ?? [])
                jobs.append(report)
                await update(.finished(report))
            }
            grants.release()
            log.emit(.operationFinished, .jobRunner, fields: LogFields(
                durationMs: milliseconds(since: start), jobCount: groups.count, completedCount: jobs.completedCount,
                failedCount: jobs.failedCount, cancelledCount: jobs.cancelledCount))
            return OperationReport(traceId: trace.traceId, jobs: jobs)
        }
    }

    /// For tools that only show something. Nothing is written.
    @concurrent
    public func inspect(
        _ plan: ToolPlan, _ url: URL, password: String? = nil, trace: TraceContext = .root()
    ) async -> Result<ToolReport, CodedError> {
        await TraceContext.$current.withValue(trace) {
            guard let job = JobID(1) else { return .failure(CodedError(.internalError)) }
            let format = FileFormat(fileExtension: url.pathExtension)
            var found: ToolReport?
            let (result, _) = await JobRunner(log: log).run(.tool(plan.tool), job: job, inputFormat: format) {
                let sources = try await open([url], for: plan)
                let made = try await log.span(.serviceRequest, .serviceClient) {
                    try await service.apply(
                        plan, on: sources.map { ($0.file.handle, $0.format) }, to: sources[0].format, password: password) { _ in }
                }
                let size = try FileAccess.regularFileSize(made.handle)
                guard size <= Int64(ToolReport.maximumBytes) else { throw CodedError(.serviceProtocolError) }
                found = try ToolReport(reading: try FileAccess.read(made.handle, at: 0, count: Int(size)))
                return JobSummary(inputBytes: sources[0].file.byteCount)
            }
            if let found { return .success(found) }
            if case .failed(let code) = result { return .failure(CodedError(code)) }
            // Only a closed window cancels, so nobody sees this.
            return .failure(CodedError(.internalError))
        }
    }

    private static func folder(_ file: URL) -> URL { file.deletingLastPathComponent() }

    private func open(_ files: [URL], for plan: ToolPlan) async throws -> [(file: OpenedFile, format: FileFormat)] {
        guard !plan.joinsFiles || files.count <= ToolCatalog.maximumJoined else { throw CodedError(.inputTooManyFiles) }
        return try await log.span(.inputOpen, .fileAccess) {
            try files.map { url in
                guard let format = FileFormat(fileExtension: url.pathExtension), ToolCatalog.accepts(plan, format)
                else { throw CodedError(.inputTypeUnsupported) }
                return (try FileAccess.open(url, as: format, maximumBytes: limits.inputBytes(for: format)), format)
            }
        }
    }

    private func commit(
        _ made: ConvertedFile, _ plan: ToolPlan, _ source: URL, in folder: URL, _ output: FileFormat, isQuarantined: Bool
    ) throws -> Placement {
        let name = OutputName(sourceName: source.lastPathComponent, format: output)
        if case .extractArchive = plan {
            return try FileCommit.placeTree(
                made.handle, parts: made.parts, in: folder, name: name, limits: limits,
                namesSingleFile: FileFormat(fileExtension: source.pathExtension) == .gz, requireQuarantine: isQuarantined)
        }
        let maximumBytes = limits.outputBytes(for: output)
        guard !made.parts.isEmpty else {
            return try FileCommit.place(made.handle, in: folder, name: name, maximumBytes: maximumBytes, requireQuarantine: isQuarantined)
        }
        let maximumParts = switch plan {
        case .split: limits.pdfPages
        case .splitMedia: ToolPlan.maximumParts
        default: 0
        }
        guard made.parts.count <= maximumParts, made.parts.allSatisfy({ $0 > 0 }) else { throw CodedError(.serviceProtocolError) }
        return try FileCommit.placeFolder(
            made.handle, parts: made.parts, in: folder, name: name, maximumBytes: maximumBytes, requireQuarantine: isQuarantined)
    }
}
