import Foundation
import os

public protocol LogSink: Sendable {
    /// Returns false when the record was lost.
    func write(_ record: LogRecord) -> Bool
    /// The service already mirrored its own events to the system log.
    var acceptsForwarded: Bool { get }
}

extension LogSink {
    public var acceptsForwarded: Bool { true }
}

/// Single entry point for logging.
public final class EventLog: Sendable {
    private let sinks: [any LogSink]
    private let minimumLevel: LogLevel
    private let environment: LogEnvironment
    private let now: @Sendable () -> Date
    private let dropped = OSAllocatedUnfairLock(initialState: 0)

    public init(
        sinks: [any LogSink], minimumLevel: LogLevel = .info, environment: LogEnvironment = .current(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sinks = sinks
        self.minimumLevel = minimumLevel
        self.environment = environment
        self.now = now
    }

    public func emit(
        _ event: EventName, _ component: LogComponent, level: LogLevel? = nil,
        trace: TraceContext? = TraceContext.current, fields: LogFields = LogFields()
    ) {
        let record = LogRecord(
            timestamp: now(), level: level ?? event.level, event: event, component: component,
            trace: trace, fields: fields, environment: environment)
        deliver(record, to: sinks)
    }

    /// Accepts a record that `ServiceEventGate` has already validated.
    public func forward(_ record: LogRecord) {
        let own = LogRecord(
            timestamp: record.timestamp, level: record.level, event: record.event, component: record.component,
            trace: record.trace, fields: record.fields, environment: environment)
        deliver(own, to: sinks.filter(\.acceptsForwarded))
    }

    private func deliver(_ record: LogRecord, to targets: [any LogSink]) {
        guard record.level >= minimumLevel else { return }
        var lost = false
        for sink in targets where !sink.write(record) { lost = true }
        if lost { return dropped.withLock { $0 += 1 } }

        let count = dropped.withLock { value in
            defer { value = 0 }
            return value
        }
        guard count > 0 else { return }
        let notice = LogRecord(
            timestamp: now(), level: .warn, event: .recordsDropped, component: .observability,
            trace: nil, fields: LogFields(recordCount: count), environment: environment)
        var noticeLost = false
        for sink in targets where !sink.write(notice) { noticeLost = true }
        if noticeLost { dropped.withLock { $0 += count } }
    }
}

/// Mirrors events to Console.app. Records contain only closed vocabulary, so they are public.
public struct SystemLogSink: LogSink {
    private let logger: Logger
    public var acceptsForwarded: Bool { false }

    public init(subsystem: String) { logger = Logger(subsystem: subsystem, category: "events") }

    public func write(_ record: LogRecord) -> Bool {
        guard let line = try? record.jsonLine() else { return false } // reported as a dropped record
        let text = String(decoding: line, as: UTF8.self)
        switch record.level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.notice("\(text, privacy: .public)")
        case .warn: logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
        return true
    }
}
