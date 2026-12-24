import FileSecurity
import Foundation
import Observability

/// Runs the choices of the Actions wheel with one trace and one result event per file.
public struct FileActions: Sendable {
    private let folders: any FolderAuthorizing
    private let log: EventLog
    private let limits: Limits

    public init(folders: any FolderAuthorizing, log: EventLog, limits: Limits = Limits()) {
        self.folders = folders
        self.log = log
        self.limits = limits
    }

    /// For actions that hand all files over at once. Every file then shares the result.
    @concurrent
    public func perform(
        _ action: FileAction, on files: [URL], trace: TraceContext, effect: @Sendable () async throws -> Void
    ) async -> OperationReport {
        await operation(action, count: files.count, trace: trace) {
            let shared: Result<Void, any Error>
            do {
                shared = .success(try await log.span(.actionPerform, .fileActions, fields: LogFields(action: action)) {
                    guard files.count <= limits.filesPerOperation else { throw CodedError(.inputTooManyFiles) }
                    try await effect()
                })
            } catch { shared = .failure(error) }
            var jobs: [JobReport] = []
            for (index, file) in files.enumerated() {
                guard let job = JobID(index + 1) else { break }
                let (result, _) = await JobRunner(log: log).run(.action(action), job: job, inputFormat: format(file)) {
                    try shared.get()
                    return JobSummary()
                }
                jobs.append(JobReport(index: index, result: result, output: nil, notices: []))
            }
            return jobs
        }
    }

    /// The only operation that changes originals. `choose` asks for the destination.
    @concurrent
    public func move(
        _ files: [URL], trace: TraceContext, choose: @Sendable () async throws -> URL,
        update: @escaping @Sendable (JobUpdate) async -> Void = { _ in }
    ) async -> OperationReport {
        await operation(.move, count: files.count, trace: trace) {
            let destination: Result<URL, any Error>
            do { destination = .success(try await log.span(.outputAuthorize, .folderAccess) { try await choose() }) } catch {
                destination = .failure(error)
            }
            // Removing a file from its folder needs the same permission as writing to it.
            var grants: [String: Result<FolderGrant, any Error>] = [:]
            if case .success = destination {
                for file in files.prefix(limits.filesPerOperation) {
                    let parent = file.deletingLastPathComponent()
                    guard grants[parent.path] == nil else { continue }
                    do {
                        grants[parent.path] = .success(try await log.span(.outputAuthorize, .folderAccess) {
                            try await folders.authorize(parent)
                        })
                    } catch { grants[parent.path] = .failure(error) }
                }
            }
            var jobs: [JobReport] = []
            for (index, file) in files.enumerated() {
                guard let job = JobID(index + 1) else { break }
                await update(.started(index: index))
                let (result, summary) = await JobRunner(log: log).run(.action(.move), job: job, inputFormat: format(file)) {
                    guard index < limits.filesPerOperation else { throw CodedError(.inputTooManyFiles) }
                    let folder = try destination.get()
                    guard let grant = grants[file.deletingLastPathComponent().path] else { throw CodedError(.moveSourceDenied) }
                    _ = try grant.get()
                    let moved = try await log.span(.fileMove, .fileCommit) { try FileMove.move(file, into: folder) }
                    return JobSummary(output: moved.url, notices: moved.lostAttributes ? [.attributesDropped] : [])
                }
                let report = JobReport(index: index, result: result, output: summary?.output, notices: summary?.notices ?? [])
                jobs.append(report)
                await update(.finished(report))
            }
            for case .success(let grant) in grants.values { grant.release() }
            return jobs
        }
    }

    /// Folders to open in Terminal. A file is never passed on, because Terminal would run a script.
    public static func terminalFolders(for files: [URL], limits: Limits = Limits()) throws -> [URL] {
        var folders: [URL] = []
        for file in files {
            let values: URLResourceValues?
            // Without an answer the item counts as a file, which is the careful choice.
            do { values = try file.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]) } catch { values = nil }
            let isFolder = values?.isDirectory == true && values?.isPackage != true && values?.isSymbolicLink != true
            let folder = isFolder ? file : file.deletingLastPathComponent()
            if !folders.contains(where: { $0.standardizedFileURL.path == folder.standardizedFileURL.path }) { folders.append(folder) }
        }
        guard folders.count <= limits.terminalFolders else { throw CodedError(.inputTooManyFiles) }
        return folders
    }

    private func format(_ file: URL) -> FileFormat? { FileFormat(fileExtension: file.pathExtension) }

    private func operation(
        _ action: FileAction, count: Int, trace: TraceContext, _ body: () async -> [JobReport]
    ) async -> OperationReport {
        let start = ContinuousClock.now
        return await TraceContext.$current.withValue(trace) {
            log.emit(.operationStarted, .jobRunner, fields: LogFields(jobCount: count, action: action))
            let jobs = await body()
            log.emit(.operationFinished, .jobRunner, fields: LogFields(
                durationMs: milliseconds(since: start), jobCount: count,
                completedCount: jobs.count { $0.result == .completed },
                failedCount: jobs.count { if case .failed = $0.result { true } else { false } },
                cancelledCount: jobs.count { $0.result == .cancelled }, action: action))
            return OperationReport(traceId: trace.traceId, jobs: jobs)
        }
    }
}
