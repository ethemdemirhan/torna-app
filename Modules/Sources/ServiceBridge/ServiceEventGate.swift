import Foundation
import Observability
import os

/// Treats log events from the service as untrusted: the service may have been taken over by a file.
final class ServiceEventGate: NSObject, ServiceEventReceiverXPC, Sendable {
    static let maximumEvents = 200
    private let trace: TraceContext
    private let log: EventLog
    private let state = OSAllocatedUnfairLock(initialState: (accepted: 0, rejectionReported: false, isRunning: false, received: 0))

    private let activity = OSAllocatedUnfairLock(initialState: (permille: 0, instant: ContinuousClock.now))
    private let onProgress: @Sendable (Double) -> Void

    init(trace: TraceContext, log: EventLog, onProgress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.trace = trace
        self.log = log
        self.onProgress = onProgress
    }

    var lastActivity: ContinuousClock.Instant { activity.withLock { $0.instant } }

    /// Only growing values count, so a hostile service can delay the time limit at most 1,000 times.
    func progress(_ permille: Int) {
        let isNew = activity.withLock { state in
            guard permille > state.permille, permille <= 1_000 else { return false }
            state = (permille, .now)
            return true
        }
        if isNew { onProgress(Double(permille) / 1_000) }
    }

    var wasAccepted: Bool { state.withLock { $0.isRunning } }
    func accepted() { state.withLock { $0.isRunning = true } }

    /// Waits for events that the reply has overtaken. The count comes from the service, so it is bounded.
    func waitForEvents(_ count: Int) async {
        let expected = min(max(0, count), Self.maximumEvents)
        for _ in 0..<200 {
            if state.withLock({ $0.received }) >= expected { return }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        let missing = expected - state.withLock { $0.received }
        if missing > 0 {
            log.emit(.recordsDropped, .serviceClient, trace: trace, fields: LogFields(recordCount: missing))
        }
    }

    func receive(_ record: Data) {
        defer { state.withLock { $0.received += 1 } }
        if let valid = validated(record), state.withLock({ state in
            guard state.accepted < Self.maximumEvents else { return false }
            state.accepted += 1
            return true
        }) {
            return log.forward(valid)
        }
        // Reported once per request, so a hostile service cannot flood the log this way either.
        let isFirst = state.withLock { state in
            defer { state.rejectionReported = true }
            return !state.rejectionReported
        }
        if isFirst { log.emit(.serviceEventRejected, .serviceClient, trace: trace) }
    }

    private func validated(_ data: Data) -> LogRecord? {
        guard data.count <= Wire.maximumMessageBytes else { return nil }
        let record: LogRecord
        do { record = try JSONDecoder().decode(LogRecord.self, from: data) } catch { return nil }
        // Only steps may come from the service. Job results are decided by Core alone.
        guard record.event == .stepFinished, record.level <= .info, record.component.runsInService,
              record.trace?.traceId == trace.traceId, record.trace?.jobId == trace.jobId,
              record.trace?.parentSpanId != nil,
              abs(record.timestamp.timeIntervalSinceNow) < 86_400 else { return nil }
        return record
    }
}
