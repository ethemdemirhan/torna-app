import Foundation

/// One row of the log screen. Its properties are the values the columns sort by, not the text they show.
public struct LogEntry: Identifiable, Sendable {
    /// Position in the log, oldest first.
    public let id: Int
    public let record: LogRecord

    public init(id: Int, record: LogRecord) {
        self.id = id
        self.record = record
    }

    public var time: Date { record.timestamp }
    public var level: LogLevel { record.level }
    public var job: Int? { record.trace?.jobId?.number }
    public var event: String { record.fields.step?.rawValue ?? record.event.rawValue }
    public var result: String? { record.fields.errorCode?.rawValue ?? record.fields.outcome?.rawValue }
    public var duration: Int64? { record.fields.durationMs }
    public var trace: String? { record.trace?.traceId.description }

    public static var newestFirst: [KeyPathComparator<LogEntry>] { [KeyPathComparator(\.time, order: .reverse)] }
}

extension [LogEntry] {
    /// Events of the same moment follow their position in the log, in the direction of the time column.
    public func ordered(by order: [KeyPathComparator<LogEntry>]) -> [LogEntry] {
        let direction = order.first { $0.keyPath == \LogEntry.time }?.order ?? .reverse
        return sorted(using: order + [KeyPathComparator(\.id, order: direction)])
    }
}

/// Keeps missing values at the end in both directions.
public struct EmptyLast<Value: Comparable & Sendable>: SortComparator {
    public var order: SortOrder

    public init(order: SortOrder = .forward) { self.order = order }

    public func compare(_ lhs: Value?, _ rhs: Value?) -> ComparisonResult {
        guard let lhs, let rhs else {
            return lhs == nil && rhs == nil ? .orderedSame : lhs == nil ? .orderedDescending : .orderedAscending
        }
        if lhs == rhs { return .orderedSame }
        return (lhs < rhs) == (order == .forward) ? .orderedAscending : .orderedDescending
    }
}
