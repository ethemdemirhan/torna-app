import Foundation
import Testing
@testable import Observability

@Suite struct LogEntryTests {
    /// Rows 1 and 2 share a moment, and row 3 has neither a duration, a result nor a trace.
    private let entries: [LogEntry] = {
        let rows: [(second: Double, level: LogLevel, duration: Int64?, outcome: LogOutcome?, job: Int?)] = [
            (1, .info, 100, .ok, 100), (2, .error, 20, .failed, 20), (2, .debug, 3, .ok, 3), (3, .warn, nil, nil, nil)]
        return rows.enumerated().map { index, row in
            LogEntry(id: index, record: LogRecord(
                timestamp: Date(timeIntervalSince1970: row.second), level: row.level, event: .stepFinished, component: .app,
                trace: row.job.map { TraceContext.root().child(job: JobID($0)) },
                fields: LogFields(outcome: row.outcome, durationMs: row.duration), environment: testEnvironment))
        }
    }()

    private func ids(_ order: KeyPathComparator<LogEntry>) -> [Int] { entries.ordered(by: [order]).map(\.id) }

    @Test func newestIsFirstAndTheSameMomentFollowsTheLog() {
        #expect(entries.shuffled().ordered(by: LogEntry.newestFirst).map(\.id) == [3, 2, 1, 0])
        #expect(ids(KeyPathComparator(\.time)) == [0, 1, 2, 3])
    }

    @Test(arguments: [SortOrder.forward, .reverse])
    func numbersAreComparedAsNumbersAndMissingOnesStayLast(_ order: SortOrder) {
        let expected = order == .forward ? [2, 1, 0, 3] : [0, 1, 2, 3]
        #expect(ids(KeyPathComparator(\.duration, comparator: EmptyLast<Int64>(), order: order)) == expected)
        #expect(ids(KeyPathComparator(\.job, comparator: EmptyLast<Int>(), order: order)) == expected)
    }

    /// The table turns the order of an existing comparator around when its header is clicked again.
    @Test func turningAColumnAroundKeepsMissingValuesLast() {
        var order = KeyPathComparator(\LogEntry.duration, comparator: EmptyLast<Int64>())
        order.order = .reverse
        #expect(ids(order) == [0, 1, 2, 3])
        order.order = .forward
        #expect(ids(order) == [2, 1, 0, 3])
    }

    @Test func levelsFollowTheirWeight() {
        #expect(ids(KeyPathComparator(\.level)) == [2, 0, 3, 1])
        #expect(ids(KeyPathComparator(\.level, order: .reverse)) == [1, 3, 0, 2])
    }

    @Test(arguments: [SortOrder.forward, .reverse])
    func everyColumnKeepsEveryRow(_ order: SortOrder) {
        let columns: [KeyPathComparator<LogEntry>] = [
            KeyPathComparator(\.time, order: order), KeyPathComparator(\.level, order: order), KeyPathComparator(\.event, order: order),
            KeyPathComparator(\.job, comparator: EmptyLast<Int>(), order: order),
            KeyPathComparator(\.result, comparator: EmptyLast<String>(), order: order),
            KeyPathComparator(\.duration, comparator: EmptyLast<Int64>(), order: order),
            KeyPathComparator(\.trace, comparator: EmptyLast<String>(), order: order)]
        for column in columns { #expect(ids(column).sorted() == [0, 1, 2, 3]) }
        for column in columns.suffix(3) { #expect(ids(column).last == 3) }
    }
}
