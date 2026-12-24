import Foundation

public func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
    let elapsed = start.duration(to: .now).components
    return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
}

extension EventLog {
    /// Runs one step in a child span and logs exactly one `step.finished`.
    /// The error is rethrown and becomes an ERROR only where the job ends.
    public func span<Value: Sendable>(
        _ step: LogStep, _ component: LogComponent, fields: LogFields = LogFields(), _ body: () async throws -> Value
    ) async throws -> Value {
        let context = TraceContext.current?.child() ?? .root()
        let start = ContinuousClock.now
        var fields = fields
        fields.step = step
        do {
            let value = try await TraceContext.$current.withValue(context, operation: body)
            fields.outcome = .ok
            fields.durationMs = milliseconds(since: start)
            emit(.stepFinished, component, trace: context, fields: fields)
            return value
        } catch {
            fields.durationMs = milliseconds(since: start)
            if error is CancellationError {
                fields.outcome = .cancelled
            } else {
                let code = (error as? CodedError)?.code ?? .internalError
                fields.outcome = code.isRejection ? .rejected : .failed
                fields.errorCode = code
            }
            emit(.stepFinished, component, trace: context, fields: fields)
            throw error
        }
    }
}
