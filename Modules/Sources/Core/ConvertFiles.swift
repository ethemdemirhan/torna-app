import FileSecurity
import Foundation
import Observability

public struct ConvertedFile: Sendable {
    public let handle: FileHandle
    /// Sizes of the files inside `handle`, empty for a single file.
    public let parts: [Int64]
    public let notices: [ConversionNotice]

    public init(handle: FileHandle, parts: [Int64] = [], notices: [ConversionNotice]) {
        self.handle = handle
        self.parts = parts
        self.notices = notices
    }
}

/// Implemented by the XPC client in the app and by fakes in tests.
public protocol ConversionService: Sendable {
    func convert(
        _ source: FileHandle, from input: FileFormat, to output: FileFormat, password: String?, quality: Double?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConvertedFile
}

public struct SourceFile: Sendable {
    public let url: URL
    /// Where the result goes.
    let folder: URL
    /// The folder the user is asked for. Covers `folder`.
    let permission: URL
    let isPasted: Bool

    /// The result is saved next to the file, or in `chosen`.
    public init(_ item: FileSelection.Item, saveIn chosen: URL? = nil) {
        url = item.url
        folder = chosen ?? item.url.deletingLastPathComponent()
        permission = chosen ?? item.root ?? folder
        isPasted = false
    }

    /// Clipboard content in a private temporary file. It may also be saved unchanged.
    public init(pasted url: URL, saveIn folder: URL) {
        self.url = url
        self.folder = folder
        permission = folder
        isPasted = true
    }

    var format: FileFormat? { FileFormat(fileExtension: url.pathExtension) }

    func canBecome(_ output: FileFormat) -> Bool {
        isPasted && format == output || FormatCatalog.outputs(for: [format]).contains(output)
    }
}

/// Permission to write to a folder until `release` is called.
public struct FolderGrant: Sendable {
    public let release: @Sendable () -> Void
    public init(release: @escaping @Sendable () -> Void = {}) { self.release = release }
}

/// Throws `CancellationError` when the user declines.
public protocol FolderAuthorizing: Sendable {
    func authorize(_ folder: URL) async throws -> FolderGrant
}

public struct JobReport: Sendable {
    public let index: Int
    public let result: JobResult
    public let output: URL?
    public let notices: [ConversionNotice]
}

public enum JobUpdate: Sendable {
    case started(index: Int)
    case progressed(index: Int, fraction: Double)
    case finished(JobReport)
}

public struct OperationReport: Sendable {
    public let traceId: TraceID
    public let jobs: [JobReport]
}

/// Converts files one after another.
public struct ConvertFiles: Sendable {
    private let service: any ConversionService
    private let folders: any FolderAuthorizing
    private let log: EventLog
    private let limits: Limits

    public init(
        service: any ConversionService, folders: any FolderAuthorizing, log: EventLog, limits: Limits = Limits()
    ) {
        self.service = service
        self.folders = folders
        self.log = log
        self.limits = limits
    }

    /// Finds the files behind a drop. One file more than allowed is kept, so the user sees why the rest is missing.
    @concurrent
    public func select(
        _ urls: [URL], for output: FileFormat, trace: TraceContext
    ) async throws -> (files: [FileSelection.Item], skipped: Int) {
        try await TraceContext.$current.withValue(trace) {
            do {
                return try await log.span(.inputScan, .fileAccess, fields: LogFields(outputFormat: output)) {
                    var selection = try FileSelection(urls, limits: limits)
                    selection.keepConvertible(to: output)
                    return (Array(selection.items.prefix(limits.filesPerOperation + 1)), selection.skipped)
                }
            } catch {
                // Ends as one failed job, so that a refused folder is not lost in the log.
                if let job = JobID(1) {
                    _ = await JobRunner(log: log).run(.conversion, job: job, inputFormat: nil, outputFormat: output) { throw error }
                }
                throw error
            }
        }
    }

    /// `trace` starts when the wheel opens. One failing file never stops the others.
    @concurrent
    public func run(
        _ files: [SourceFile], to output: FileFormat, password: String? = nil, quality: Double? = nil, trace: TraceContext = .root(), skipped: Int? = nil,
        update: @escaping @Sendable (JobUpdate) async -> Void = { _ in }
    ) async -> OperationReport {
        let start = ContinuousClock.now
        return await TraceContext.$current.withValue(trace) {
            log.emit(.operationStarted, .jobRunner, fields: LogFields(outputFormat: output, jobCount: files.count, skippedCount: skipped))
            // Asked before any work, once per folder.
            let allowed = files.prefix(limits.filesPerOperation).filter { $0.canBecome(output) }
            let grants = await FolderGrants(allowed.map(\.permission), folders: folders, log: log)
            var jobs: [JobReport] = []
            for (index, file) in files.enumerated() {
                guard let job = JobID(index + 1) else { break }
                await update(.started(index: index))
                let report = await convert(
                    file, index: index, job: job, to: output, password: password, quality: quality, grant: grants[file.permission], update: update)
                jobs.append(report)
                await update(.finished(report))
            }
            grants.release()
            log.emit(.operationFinished, .jobRunner, fields: LogFields(
                outputFormat: output, durationMs: milliseconds(since: start), jobCount: files.count,
                completedCount: jobs.completedCount, failedCount: jobs.failedCount, cancelledCount: jobs.cancelledCount))
            return OperationReport(traceId: trace.traceId, jobs: jobs)
        }
    }

    private func convert(
        _ file: SourceFile, index: Int, job: JobID, to output: FileFormat, password: String?, quality: Double?,
        grant: Result<FolderGrant, any Error>?,
        update: @escaping @Sendable (JobUpdate) async -> Void
    ) async -> JobReport {
        let input = file.format
        let (result, summary) = await JobRunner(log: log).run(
            .conversion, job: job, inputFormat: input, outputFormat: output
        ) {
            guard index < limits.filesPerOperation else { throw CodedError(.inputTooManyFiles) }
            guard let input else { throw CodedError(.inputTypeUnsupported) }
            guard file.canBecome(output), let grant else { throw CodedError(.conversionUnsupported) }
            _ = try grant.get()

            let opened = try await log.span(.inputOpen, .fileAccess) {
                try FileAccess.open(file.url, as: input, maximumBytes: limits.inputBytes(for: input))
            }
            let converted: ConvertedFile
            if input == output {
                // Saved as it is. The app looks at the first bytes only and never parses the content.
                try await log.span(.inputValidate, .validation) {
                    try TypeValidation.validate(opened.handle, declared: input, limits: limits)
                }
                converted = ConvertedFile(handle: opened.handle, notices: [])
            } else {
                converted = try await log.forwardingProgress(of: index, to: update) { progress in
                    try await service.convert(opened.handle, from: input, to: output, password: password, quality: quality, progress: progress)
                }
            }
            let placement = try await log.span(.outputCommit, .fileCommit) {
                let name = OutputName(sourceName: file.url.lastPathComponent, format: output)
                let maximumBytes = limits.outputBytes(for: output)
                guard converted.parts.isEmpty else {
                    guard converted.parts.count <= limits.pdfPages, converted.parts.allSatisfy({ $0 > 0 })
                    else { throw CodedError(.serviceProtocolError) }
                    return try FileCommit.placeFolder(
                        converted.handle, parts: converted.parts, in: file.folder, name: name,
                        maximumBytes: maximumBytes, requireQuarantine: opened.isQuarantined)
                }
                return try FileCommit.place(
                    converted.handle, in: file.folder, name: name, maximumBytes: maximumBytes,
                    requireQuarantine: opened.isQuarantined)
            }
            return JobSummary(
                output: placement.url, notices: converted.notices,
                inputBytes: opened.byteCount, outputBytes: placement.byteCount)
        }
        return JobReport(index: index, result: result, output: summary?.output, notices: summary?.notices ?? [])
    }
}

/// Permissions of one operation. Each folder is asked for once, before any work.
struct FolderGrants: Sendable {
    private var results: [String: Result<FolderGrant, any Error>] = [:]

    init(_ urls: [URL], folders: any FolderAuthorizing, log: EventLog) async {
        for folder in urls where results[folder.path] == nil {
            do {
                results[folder.path] = .success(
                    try await log.span(.outputAuthorize, .folderAccess) { try await folders.authorize(folder) })
            } catch { results[folder.path] = .failure(error) }
        }
    }

    subscript(_ folder: URL) -> Result<FolderGrant, any Error>? { results[folder.path] }

    func release() { for case .success(let grant) in results.values { grant.release() } }
}

extension [JobReport] {
    var completedCount: Int { count { $0.result == .completed } }
    var failedCount: Int { count { if case .failed = $0.result { true } else { false } } }
    var cancelledCount: Int { count { $0.result == .cancelled } }
}

extension EventLog {
    /// Updates pass through one stream, so they arrive in order and end before the job does.
    func forwardingProgress(
        of index: Int, to update: @escaping @Sendable (JobUpdate) async -> Void,
        _ body: (@escaping @Sendable (Double) -> Void) async throws -> ConvertedFile
    ) async throws -> ConvertedFile {
        let (fractions, continuation) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let forwarding = Task { for await fraction in fractions { await update(.progressed(index: index, fraction: fraction)) } }
        let result: Result<ConvertedFile, any Error>
        do {
            result = .success(try await span(.serviceRequest, .serviceClient) { try await body { continuation.yield($0) } })
        } catch { result = .failure(error) }
        continuation.finish()
        await forwarding.value
        return try result.get()
    }
}
