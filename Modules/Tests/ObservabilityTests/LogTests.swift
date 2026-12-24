import Foundation
import os
import Testing
@testable import Observability

final class MemorySink: LogSink {
    private let state = OSAllocatedUnfairLock(initialState: (records: [LogRecord](), isBroken: false))
    var records: [LogRecord] { state.withLock { $0.records } }
    func setBroken(_ value: Bool) { state.withLock { $0.isBroken = value } }
    func write(_ record: LogRecord) -> Bool {
        state.withLock { state in
            if state.isBroken { return false }
            state.records.append(record)
            return true
        }
    }
}

let testEnvironment = LogEnvironment(appVersion: "0.1.0", osVersion: "14.5")

func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
}

@Suite struct TraceTests {
    @Test func identifiersFollowW3CFormat() {
        for _ in 0..<200 {
            let context = TraceContext.root()
            #expect(TraceID(context.traceId.description) == context.traceId)
            #expect(SpanID(context.spanId.description) == context.spanId)
        }
        #expect(TraceID(String(repeating: "0", count: 32)) == nil)
        #expect(TraceID(String(repeating: "A", count: 32)) == nil)
        #expect(TraceID("abc") == nil)
        #expect(SpanID("0000000000000001") != nil)
    }

    @Test func childKeepsTraceAndLinksParent() throws {
        let root = TraceContext.root()
        let job = try #require(JobID(1))
        let child = root.child(job: job)
        #expect(child.traceId == root.traceId)
        #expect(child.parentSpanId == root.spanId)
        #expect(child.child().jobId == job)
        #expect(job.description == "job-01")
    }

    @Test func jobIDRejectsForeignText() {
        for text in ["\"job-1\"", "\"job-x\"", "\"job-0\"", "\"secret\"", "\"job-01\\n\""] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(JobID.self, from: Data(text.utf8)) }
        }
    }

    @Test func spanLogsOneStepAndRethrows() async {
        let sink = MemorySink()
        let log = EventLog(sinks: [sink], environment: testEnvironment)
        let root = TraceContext.root()
        await TraceContext.$current.withValue(root) {
            await #expect(throws: CodedError(.inputTooLarge)) {
                try await log.span(.inputOpen, .fileAccess) { throw CodedError(.inputTooLarge) }
            }
        }
        #expect(sink.records.count == 1)
        #expect(sink.records.first?.trace?.parentSpanId == root.spanId)
        #expect(sink.records.first?.fields.outcome == .rejected)
        #expect(sink.records.first?.level == .info)
    }
}

@Suite struct RecordTests {
    @Test func recordMatchesSpecifiedShapeAndRoundTrips() throws {
        let trace = TraceContext.root().child(job: JobID(1))
        let record = LogRecord(
            timestamp: Date(timeIntervalSince1970: 1_768_468_364.318), level: .error, event: .conversionFailed,
            component: .jobRunner, trace: trace,
            fields: LogFields(errorCode: .inputTypeMismatch, inputFormat: .png, inputBytes: 5),
            environment: testEnvironment)
        let line = try record.jsonLine()
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1)
        #expect(object["timestamp"] as? String == "2026-01-15T09:12:44.318Z")
        #expect(object["level"] as? String == "ERROR")
        #expect(object["errorCode"] as? String == "INPUT_TYPE_MISMATCH")
        #expect(object["jobId"] as? String == "job-01")
        #expect(object["traceId"] as? String == trace.traceId.description)
        #expect(!line.contains(0x0A))
        let decoded = try JSONDecoder().decode(LogRecord.self, from: line)
        #expect(decoded.fields == record.fields)
        #expect(decoded.trace == trace)
    }

    @Test func versionTextCannotCarryOtherContent() {
        #expect(VersionText("1.2.3").description == "1.2.3")
        #expect(VersionText("1\n{\"level\":\"ERROR\"}").description == "unknown")
        #expect(VersionText("/Users/someone").description == "unknown")
    }

    @Test func forgedMessageIsIgnoredWhenDecoding() throws {
        let record = LogRecord(
            timestamp: Date(), level: .info, event: .appStarted, component: .app, trace: nil,
            fields: LogFields(), environment: testEnvironment)
        let text = String(decoding: try record.jsonLine(), as: UTF8.self)
            .replacing("Application started", with: "/Users/someone/secret.pdf")
        let decoded = try JSONDecoder().decode(LogRecord.self, from: Data(text.utf8))
        #expect(decoded.message == "Application started")
    }

    @Test func messagesExplainThemselves() {
        let messages = EventName.allCases.map(\.message) + ErrorCode.allCases.map(\.message)
            + LogStep.allCases.map(\.message)
        #expect(Set(messages).count == messages.count)
        for message in messages {
            #expect(message.count >= 13)
            #expect(!message.localizedCaseInsensitiveContains("error occurred"))
        }
    }

    @Test(arguments: ["docs/logging.md", "docs/tr/logging.md"]) func everyEventAndCodeIsDocumented(_ file: String) throws {
        let root = URL(filePath: #filePath).appending(path: "../../../../\(file)").standardizedFileURL
        let document = try String(contentsOf: root, encoding: .utf8)
        for name in EventName.allCases.map(\.rawValue) + ErrorCode.allCases.map(\.rawValue)
            + LogStep.allCases.map(\.rawValue) {
            #expect(document.contains("`\(name)`"), "\(name) is missing from \(file)")
        }
    }
}

@Suite struct EventLogTests {
    @Test func debugIsHiddenByDefault() {
        let sink = MemorySink()
        EventLog(sinks: [sink], environment: testEnvironment).emit(.appStarted, .app, level: .debug)
        #expect(sink.records.isEmpty)
    }

    @Test func droppedRecordsAreCountedAndReported() {
        let sink = MemorySink()
        let log = EventLog(sinks: [sink], environment: testEnvironment)
        sink.setBroken(true)
        for _ in 0..<3 { log.emit(.appStarted, .app) }
        sink.setBroken(false)
        log.emit(.appStarted, .app)
        #expect(sink.records.map(\.event) == [.appStarted, .recordsDropped])
        #expect(sink.records.last?.fields.recordCount == 3)
        log.emit(.appStarted, .app)
        #expect(sink.records.count == 3)
    }
}

@Suite struct FileLogSinkTests {
    private func record(_ date: Date) -> LogRecord {
        LogRecord(timestamp: date, level: .info, event: .appStarted, component: .app, trace: nil,
                  fields: LogFields(), environment: testEnvironment)
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test func filesArePrivate() throws {
        let folder = temporaryFolder()
        defer { #expect(throws: Never.self) { try FileManager.default.removeItem(at: folder) } }
        #expect(FileLogSink(folder: folder).write(record(Date())))
        #expect(try permissions(folder) == 0o700)
        let name = try #require(try names(folder).first)
        #expect(try permissions(folder.appending(path: name)) == 0o600)
    }

    @Test func rotatesBySizeAndDayAndRemovesExpired() throws {
        let folder = temporaryFolder()
        defer { #expect(throws: Never.self) { try FileManager.default.removeItem(at: folder) } }
        let start = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01
        let size = try record(start).jsonLine().count + 1
        let sink = FileLogSink(folder: folder, policy: .init(maximumFileBytes: size * 2, retentionDays: 14))
        for _ in 0..<3 { #expect(sink.write(record(start))) }
        #expect(try names(folder) == ["events-2026-01-01-001.jsonl", "events-2026-01-01-002.jsonl"])
        try Data().write(to: folder.appending(path: "unrelated.txt"))
        #expect(sink.write(record(start.addingTimeInterval(14 * 86_400))))
        #expect(try names(folder).count == 4)
        #expect(sink.write(record(start.addingTimeInterval(15 * 86_400))))
        #expect(try names(folder) == [
            "events-2026-01-15-001.jsonl", "events-2026-01-16-001.jsonl", "unrelated.txt"])
    }

    @Test func newPolicyWorksAtOnce() throws {
        let folder = temporaryFolder()
        defer { #expect(throws: Never.self) { try FileManager.default.removeItem(at: folder) } }
        let start = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01
        let sink = FileLogSink(folder: folder)
        #expect(sink.write(record(start)))
        #expect(sink.write(record(start.addingTimeInterval(5 * 86_400))))
        #expect(try names(folder).count == 2)
        sink.policy = .init(maximumFileBytes: 5_000_000, retentionDays: 1)
        #expect(sink.write(record(start.addingTimeInterval(5 * 86_400))))
        #expect(try names(folder) == ["events-2026-01-06-001.jsonl"])
    }

    @Test func appendsAfterRestart() throws {
        let folder = temporaryFolder()
        defer { #expect(throws: Never.self) { try FileManager.default.removeItem(at: folder) } }
        let now = Date()
        #expect(FileLogSink(folder: folder).write(record(now)))
        #expect(FileLogSink(folder: folder).write(record(now)))
        let name = try #require(try names(folder).first)
        let lines = try String(contentsOf: folder.appending(path: name), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
    }

    @Test func unwritableFolderReportsLossWithoutCrashing() {
        #expect(!FileLogSink(folder: URL(filePath: "/dev/null/logs")).write(record(Date())))
    }

    @Test func symbolicLinkIsNotFollowed() throws {
        let folder = temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { #expect(throws: Never.self) { try FileManager.default.removeItem(at: folder) } }
        let victim = folder.appending(path: "victim")
        try Data("keep".utf8).write(to: victim)
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "events-2026-01-01-001.jsonl"), withDestinationURL: victim)
        #expect(!FileLogSink(folder: folder).write(record(date)))
        #expect(try Data(contentsOf: victim) == Data("keep".utf8))
    }
}

@Suite struct LogReaderTests {
    @Test func findsOneTraceAcrossFilesAndIgnoresForeignLines() async throws {
        let folder = temporaryFolder()
        let sink = FileLogSink(folder: folder)
        let trace = TraceContext.root()
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        for (offset, context) in [(0.0, trace), (1, TraceContext.root()), (86_400, trace.child())] {
            #expect(sink.write(LogRecord(
                timestamp: start.addingTimeInterval(offset), level: .info, event: .appStarted, component: .app,
                trace: context, fields: LogFields(), environment: testEnvironment)))
        }
        try Data("{\"secret\":\"/Users/someone\"}\n{half".utf8)
            .write(to: folder.appending(path: "events-2026-01-03-001.jsonl"))
        let reader = LogReader(folder: folder)
        #expect(try await reader.records().count == 3)
        #expect(try await reader.records(limit: 2).count == 2)
        let found = try await reader.records(trace: trace.traceId)
        #expect(found.map(\.timestamp) == [start, start.addingTimeInterval(86_400)])
        let text = try LogReader.diagnostics(found)
        #expect(text.split(separator: "\n").count == 2)
        #expect(!text.contains("secret"))
        try FileManager.default.removeItem(at: folder)
    }

    @Test func missingFolderIsEmpty() async throws {
        #expect(try await LogReader(folder: temporaryFolder()).records().isEmpty)
    }
}
