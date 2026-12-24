import FileSecurity
import Foundation
import Observability

public enum JobKind: Sendable {
    case conversion
    case action(FileAction)
    case tool(Tool)
    case preview

    var events: (started: EventName, completed: EventName, failed: EventName, cancelled: EventName) {
        switch self {
        case .conversion: (.conversionStarted, .conversionCompleted, .conversionFailed, .conversionCancelled)
        case .action: (.actionStarted, .actionCompleted, .actionFailed, .actionCancelled)
        case .tool: (.toolStarted, .toolCompleted, .toolFailed, .toolCancelled)
        case .preview: (.previewStarted, .previewCompleted, .previewFailed, .previewCancelled)
        }
    }
}

public enum JobResult: Sendable, Equatable {
    case completed
    case failed(ErrorCode)
    case cancelled
}

/// What a finished job produced. Only the sizes reach the log.
public struct JobSummary: Sendable {
    public var output: URL?
    public var notices: [ConversionNotice] = []
    public var inputBytes: Int64?
    public var outputBytes: Int64?

    public init(
        output: URL? = nil, notices: [ConversionNotice] = [], inputBytes: Int64? = nil, outputBytes: Int64? = nil
    ) {
        self.output = output
        self.notices = notices
        self.inputBytes = inputBytes
        self.outputBytes = outputBytes
    }
}

/// The only place that ends a job. One call always writes exactly one result event.
public struct JobRunner: Sendable {
    private let log: EventLog

    public init(log: EventLog) { self.log = log }

    public func run(
        _ kind: JobKind, job: JobID, inputFormat: FileFormat?, outputFormat: FileFormat? = nil,
        _ body: () async throws -> JobSummary
    ) async -> (result: JobResult, summary: JobSummary?) {
        let context = (TraceContext.current ?? .root()).child(job: job)
        let start = ContinuousClock.now
        var fields = LogFields(inputFormat: inputFormat, outputFormat: outputFormat)
        if case .action(let action) = kind { fields.action = action }
        if case .tool(let tool) = kind { fields.tool = tool }
        let events = kind.events
        log.emit(events.started, .jobRunner, trace: context, fields: fields)

        let event: EventName
        let result: JobResult
        var summary: JobSummary?
        do {
            let finished = try await TraceContext.$current.withValue(context) {
                try Task.checkCancellation()
                return try await body()
            }
            fields.inputBytes = finished.inputBytes
            fields.outputBytes = finished.outputBytes
            summary = finished
            (event, result) = (events.completed, .completed)
        } catch is CancellationError {
            (event, result) = (events.cancelled, .cancelled)
        } catch {
            // Unknown errors may contain paths, so only a code is kept.
            let code = (error as? CodedError)?.code ?? .internalError
            fields.errorCode = code
            (event, result) = (events.failed, .failed(code))
        }
        fields.durationMs = milliseconds(since: start)
        log.emit(event, .jobRunner, trace: context, fields: fields)
        return (result, summary)
    }
}
