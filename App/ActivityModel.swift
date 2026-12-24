import Core
import FileSecurity
import Foundation
import Observability
import Observation
import ToolPlan

/// Files of this session and their results. File names stay here and never reach the log.
@MainActor
@Observable
final class ActivityModel {
    enum State: Equatable {
        case waiting, running
        case finished(JobResult)
    }

    struct Row: Identifiable {
        let id = UUID()
        let source: URL
        let kind: LibraryRecord.Kind
        let trace: TraceID
        var state = State.waiting
        var output: URL?
        var progress = 0.0
        var notices: [ConversionNotice] = []
        /// Made while the file may still be read, for the history.
        fileprivate(set) var sourceReference: FileReference?
        fileprivate(set) var outputReference: FileReference?
    }

    private(set) var rows: [Row] = []
    /// Files inside dropped folders that were left out, since the list was last cleared.
    private(set) var skipped = 0
    /// Includes the time before a folder's files are listed and until a password was asked for.
    private var operations = 0
    @ObservationIgnored var onFailure: (([Row]) -> Void)?
    /// Protected files, whether a password was tried already, and how to go on with one.
    @ObservationIgnored var onPassword: ((_ files: [URL], _ isWrong: Bool, _ retry: @escaping (String) -> Void) -> Void)?
    @ObservationIgnored var onRecord: ((LibraryRecord) -> Void)?
    /// A conversion or a tool made a new file.
    @ObservationIgnored var onResult: ((_ result: URL, _ original: URL) -> Void)?
    @ObservationIgnored var onMove: ((_ old: URL, _ new: URL) -> Void)?
    /// Where results go instead of the folder of their original.
    @ObservationIgnored var outputFolder: () -> URL? = { nil }
    @ObservationIgnored var quality: (FileFormat) -> Double? = { _ in nil }
    @ObservationIgnored private let convert: ConvertFiles
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var last: Task<Void, Never>?

    init(convert: ConvertFiles) { self.convert = convert }

    var isBusy: Bool { operations > 0 }

    /// Operations run one after another, in the order they were started.
    func start(_ urls: [URL], to format: FileFormat, trace: TraceContext) {
        guard !urls.isEmpty else { return }
        let folder = outputFolder()
        enqueue { [weak self, convert] previous in
            do {
                let found = try await convert.select(urls, for: format, trace: trace)
                self?.skipped += found.skipped
                let ids = self?.addRows(found.files.map(\.url), .conversion(format), trace) ?? []
                await previous?.value
                await self?.run(
                    found.files.map { SourceFile($0, saveIn: folder) }, ids, to: format, trace: trace,
                    skipped: found.skipped > 0 ? found.skipped : nil)
            } catch {
                let ids = self?.addRows(Array(urls.prefix(1)), .conversion(format), trace) ?? []
                let result = error is CancellationError ? JobResult.cancelled : .failed((error as? CodedError)?.code ?? .internalError)
                for id in ids { self?.change(id) { $0.state = .finished(result) } }
                self?.reportFailures(ids)
            }
        }
    }

    /// `done` runs in every case, so the temporary file is always removed.
    func startPasted(_ file: URL, saveIn folder: URL, to format: FileFormat, trace: TraceContext, done: @escaping () -> Void) {
        let ids = addRows([file], .conversion(format), trace)
        enqueue { [weak self] previous in
            await previous?.value
            await self?.run(
                [SourceFile(pasted: file, saveIn: folder)], ids, to: format, trace: trace, skipped: nil, isPasted: true)
            done()
        }
    }

    func startTool(_ plan: ToolPlan, on files: [URL], with tools: RunTool, password: String? = nil, trace: TraceContext) {
        let ids = addRows(Array(files.prefix(RunTool.jobCount(plan, files: files.count))), .tool(plan.tool), trace)
        let folder = outputFolder()
        enqueue { [weak self] previous in
            await previous?.value
            _ = await tools.run(plan, on: files, saveIn: folder, password: password, trace: trace) { [weak self] in
                await self?.apply($0, ids, isPasted: false)
            }
            self?.finish(ids, isPasted: false) { [weak self] locked, password in
                let again = plan.joinsFiles ? files : locked.map { files[$0] }
                self?.startTool(plan, on: again, with: tools, password: password, trace: .root())
            }
        }
    }

    /// The folder is asked for at once, but files move only after earlier operations are done with them.
    func startMove(
        _ files: [URL], with actions: FileActions, trace: TraceContext, choose: @escaping @Sendable () async throws -> URL
    ) {
        let ids = addRows(files, .action(.move), trace)
        enqueue { [weak self] previous in
            _ = await actions.move(files, trace: trace, choose: {
                let folder = try await choose()
                await previous?.value
                return folder
            }, update: { [weak self] in await self?.apply($0, ids, isPasted: false) })
            self?.finish(ids, isPasted: false)
        }
    }

    private func enqueue(_ body: @escaping @MainActor (Task<Void, Never>?) async -> Void) {
        let previous = last
        let key = UUID()
        operations += 1
        let task = Task { [weak self] in
            await body(previous)
            self?.tasks[key] = nil
            self?.operations -= 1
        }
        tasks[key] = task
        last = task
    }

    private func addRows(_ files: [URL], _ kind: LibraryRecord.Kind, _ trace: TraceContext) -> [UUID] {
        let new = files.map { Row(source: $0, kind: kind, trace: trace.traceId) }
        rows.append(contentsOf: new)
        return new.map(\.id)
    }

    private func run(
        _ files: [SourceFile], _ ids: [UUID], to format: FileFormat, password: String? = nil, trace: TraceContext, skipped: Int?,
        isPasted: Bool = false
    ) async {
        guard !files.isEmpty else { return }
        _ = await convert.run(files, to: format, password: password, quality: quality(format), trace: trace, skipped: skipped) { [weak self] in
            await self?.apply($0, ids, isPasted: isPasted)
        }
        finish(ids, isPasted: isPasted) { [weak self] locked, password in
            guard let self else { return }
            let again = locked.map { files[$0] }
            let trace = TraceContext.root()
            let ids = addRows(again.map(\.url), .conversion(format), trace)
            enqueue { [weak self] previous in
                await previous?.value
                await self?.run(again, ids, to: format, password: password, trace: trace, skipped: nil)
            }
        }
    }

    /// `retry` gets the positions of files that need a password.
    private func finish(_ ids: [UUID], isPasted: Bool, retry: (([Int], String) -> Void)? = nil) {
        let done = rows.filter { ids.contains($0.id) }
        // An operation the user gave up entirely left nothing behind to remember.
        if let first = done.first, done.contains(where: { $0.state != .finished(.cancelled) }) {
            onRecord?(LibraryRecord(kind: first.kind, items: done.prefix(LibraryRecord.maximumItems).map {
                .init(source: $0.sourceReference, output: $0.outputReference, isCompleted: $0.state == .finished(.completed))
            }, fileCount: ids.count))
        }
        let locked = ids.indices.filter { index in
            guard let state = done.first(where: { $0.id == ids[index] })?.state else { return false }
            return state == .finished(.failed(.pdfPasswordRequired)) || state == .finished(.failed(.pdfPasswordWrong))
        }
        guard let retry, let onPassword, !locked.isEmpty else { return reportFailures(ids) }
        let lockedIDs = Set(locked.map { ids[$0] })
        let isWrong = done.contains { $0.state == .finished(.failed(.pdfPasswordWrong)) }
        onPassword(done.filter { lockedIDs.contains($0.id) }.map(\.source), isWrong) { [weak self] password in
            self?.rows.removeAll { lockedIDs.contains($0.id) }
            retry(locked, password)
        }
        reportFailures(ids.filter { !lockedIDs.contains($0) })
    }

    func cancelAll() { for task in tasks.values { task.cancel() } }

    func clearFinished() {
        skipped = 0
        rows.removeAll { if case .finished = $0.state { true } else { false } }
    }

    private func apply(_ update: JobUpdate, _ ids: [UUID], isPasted: Bool) {
        switch update {
        case .started(let index):
            change(ids[index]) { $0.state = .running }
        case .progressed(let index, let fraction):
            change(ids[index]) { $0.progress = fraction }
        case .finished(let report):
            change(ids[report.index]) {
                $0.state = .finished(report.result)
                $0.output = report.output
                $0.notices = report.notices
                guard report.index < LibraryRecord.maximumItems else { return }
                // Pasted content is a temporary file that is about to be deleted.
                if !isPasted { $0.sourceReference = FileReference($0.source) }
                $0.outputReference = report.output.map { FileReference($0) }
            }
            guard let row = rows.first(where: { $0.id == ids[report.index] }), let output = report.output else { return }
            if case .action(.move) = row.kind { onMove?(row.source, output) } else { onResult?(output, row.source) }
        }
    }

    private func change(_ id: UUID, _ body: (inout Row) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        body(&rows[index])
    }

    private func reportFailures(_ ids: [UUID]) {
        let failed = rows.filter { row in
            guard ids.contains(row.id), case .finished(.failed) = row.state else { return false }
            return true
        }
        if !failed.isEmpty { onFailure?(failed) }
    }
}
