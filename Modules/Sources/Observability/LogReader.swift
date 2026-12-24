import Foundation

/// Reads events back for the log screen and the diagnostics file.
public struct LogReader: Sendable {
    private let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// Oldest first. Without a trace only the newest `limit` records are returned.
    @concurrent
    public func records(trace: TraceID? = nil, limit: Int = 1_000) async throws -> [LogRecord] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            throw CodedError(.inputOpenFailed)
        }
        let decoder = JSONDecoder()
        var found: [LogRecord] = []
        // Names contain the day and a number, so their order is the order in time.
        for name in names.filter({ $0.hasPrefix("events-") && $0.hasSuffix(".jsonl") }).sorted(by: >) {
            try Task.checkCancellation()
            let data: Data
            do { data = try Data(contentsOf: folder.appending(path: name)) } catch { throw CodedError(.inputOpenFailed) }
            var page: [LogRecord] = []
            for line in data.split(separator: 0x0A) {
                // A half-written or foreign line is skipped, so nothing unknown reaches the screen or an export.
                let record: LogRecord
                do { record = try decoder.decode(LogRecord.self, from: line) } catch { continue }
                if trace == nil || record.trace?.traceId == trace { page.append(record) }
            }
            found = page + found
            if found.count >= limit { break }
        }
        // Service events are written when they arrive, so sort by when they happened.
        return Array(found.suffix(limit)).enumerated().sorted {
            ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset)
        }.map(\.element)
    }

    /// The exact text of a diagnostics file. Built from decoded records only.
    public static func diagnostics(_ records: [LogRecord]) throws -> String {
        try records.map { String(decoding: try $0.jsonLine(), as: UTF8.self) }.joined(separator: "\n") + "\n"
    }
}
