import Converters
import FileSecurity
import Foundation
import ImageIO
import Observability
import os
import Testing
import ToolPlan
@testable import ServiceBridge

final class MemorySink: LogSink {
    private let state = OSAllocatedUnfairLock(initialState: [LogRecord]())
    var records: [LogRecord] { state.withLock { $0 } }
    func write(_ record: LogRecord) -> Bool { state.withLock { $0.append(record) }; return true }
}

private func echo(_ sources: [FileHandle]) -> ServiceOutput { ServiceOutput(handle: sources[0], notices: []) }

private func samplePNG() throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

/// Runs a real XPC connection to an anonymous listener inside the test process.
private final class Harness {
    let sink = MemorySink()
    let listener = NSXPCListener.anonymous()
    let host: ServiceHost
    let client: ServiceClient
    let exits = OSAllocatedUnfairLock(initialState: 0)
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")

    init(
        timeout: Duration = .seconds(10), clientRequirement: String? = nil, serviceRequirement: String? = nil,
        handler: @escaping ServiceHost.Handler
    ) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        host = ServiceHost(requirement: serviceRequirement, localSinks: [], 
            policy: .init(idle: .milliseconds(200), abandoned: .milliseconds(50)),
            onExit: { [exits] in exits.withLock { $0 += 1 } }, handler: handler)
        listener.delegate = host
        listener.resume()
        let endpoint = OSAllocatedUnfairLock(uncheckedState: listener.endpoint)
        client = ServiceClient(requirement: clientRequirement, timeout: timeout, log: EventLog(sinks: [sink])) {
            NSXPCConnection(listenerEndpoint: endpoint.withLockUnchecked { $0 })
        }
    }

    deinit {
        listener.invalidate()
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") }
    }

    @discardableResult
    func perform(
        _ data: Data = Data("text".utf8), declared: FileFormat = .txt, output: FileFormat = .md, trace: TraceContext = .root()
    ) async throws -> ServiceOutput {
        let url = folder.appending(path: UUID().uuidString)
        try data.write(to: url)
        let source = try FileHandle(forReadingFrom: url)
        return try await TraceContext.$current.withValue(trace) {
            try await client.perform(.convert, on: source, declared: declared, output: output)
        }
    }
}

@Suite struct ConnectionTests {
    @Test func traceCrossesTheBorderUnbroken() async throws {
        let harness = try Harness { request, sources, log in
            let root = FileManager.default.temporaryDirectory.appending(path: "tests-work-\(request.trace.spanId)")
            let output = try await RequestHandler(storage: PrivateStorage(root: root)).perform(request, sources, log)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
            try FileManager.default.removeItem(at: root)
            return output
        }
        let trace = TraceContext.root().child(job: JobID(3))
        let output = try await harness.perform(try samplePNG(), declared: .png, output: .jpg, trace: trace)
        #expect(try output.handle.readToEnd()?.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
        #expect(harness.sink.records.map(\.fields.step) == [.inputSnapshot, .inputValidate, .convert, .outputVerify])
        for record in harness.sink.records {
            #expect(record.trace?.traceId == trace.traceId)
            #expect(record.trace?.parentSpanId == trace.spanId)
            #expect(record.trace?.jobId?.number == 3)
        }
    }

    @Test func serviceErrorsArriveAsCodes() async throws {
        let coded = try Harness { _, _, _ in throw CodedError(.inputTypeMismatch) }
        await #expect(throws: CodedError(.inputTypeMismatch)) { try await coded.perform() }
        let foreign = try Harness { _, _, _ in throw CocoaError(.fileReadNoPermission) }
        await #expect(throws: CodedError(.internalError)) { try await foreign.perform() }
    }

    @Test func stuckServiceTimesOut() async throws {
        let harness = try Harness(timeout: .milliseconds(100)) { _, sources, _ in
            try await Task.sleep(for: .seconds(5))
            return echo(sources)
        }
        await #expect(throws: CodedError(.serviceTimeout)) { try await harness.perform() }
    }

    /// The limit is about standing still, not about the total time.
    @Test func progressExtendsTheTimeLimit() async throws {
        let harness = try Harness(timeout: .milliseconds(400)) { _, sources, _ in
            for step in 1...8 {
                try await Task.sleep(for: .milliseconds(100))
                ServiceProgress.report(Double(step) / 10)
            }
            return ServiceOutput(handle: sources[0], parts: [1, 3], notices: [.imagesDropped(2)])
        }
        let output = try await harness.perform()
        #expect(output.parts == [1, 3] && output.notices == [.imagesDropped(2)])
    }

    @Test func onlyGrowingProgressCounts() {
        let seen = OSAllocatedUnfairLock(initialState: [Double]())
        let gate = ServiceEventGate(trace: .root(), log: EventLog(sinks: [])) { value in seen.withLock { $0.append(value) } }
        for value in [100, 100, 50, -1, 1_001, .max, 200] { gate.progress(value) }
        #expect(seen.withLock { $0 } == [0.1, 0.2])
    }

    @Test func cancellationDoesNotWaitForTheService() async throws {
        let harness = try Harness { _, sources, _ in
            try await Task.sleep(for: .seconds(5))
            return echo(sources)
        }
        let client = harness.client
        let file = harness.folder.appending(path: "input")
        try Data("text".utf8).write(to: file)
        let source = try FileHandle(forReadingFrom: file)
        let start = ContinuousClock.now
        let task = Task { try await client.perform(.convert, on: source, declared: .txt, output: .md) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(start.duration(to: .now) < .seconds(3))
    }

    @Test func lostConnectionIsACrash() async throws {
        let harness = try Harness { _, sources, _ in echo(sources) }
        harness.listener.invalidate()
        await #expect(throws: CodedError(.serviceCrashed)) { try await harness.perform() }
    }

    /// The service exits when idle. The next request can reach the process while it is exiting.
    @Test func requestLostToAnExitingServiceIsRetried() async throws {
        let harness = try Harness { _, sources, _ in echo(sources) }
        let gone = NSXPCListener.anonymous()
        gone.resume()
        let endpoints = OSAllocatedUnfairLock(uncheckedState: [harness.listener.endpoint, gone.endpoint, gone.endpoint])
        gone.invalidate()
        let client = ServiceClient(requirement: nil, timeout: .seconds(10), log: EventLog(sinks: [])) {
            NSXPCConnection(listenerEndpoint: endpoints.withLockUnchecked { $0.count > 1 ? $0.removeLast() : $0[0] })
        }
        let file = harness.folder.appending(path: "input")
        try Data("text".utf8).write(to: file)
        _ = try await client.perform(.convert, on: try FileHandle(forReadingFrom: file), declared: .txt, output: .md)
    }

    /// A file that crashes the parser must not be tried again and again.
    @Test func crashAfterAcceptanceIsNotRetried() async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let connection = OSAllocatedUnfairLock<NSXPCConnection?>(uncheckedState: nil)
        let harness = try Harness { _, sources, _ in
            calls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(100))
            connection.withLockUnchecked { $0?.invalidate() }
            try await Task.sleep(for: .seconds(1))
            return echo(sources)
        }
        let endpoint = OSAllocatedUnfairLock(uncheckedState: harness.listener.endpoint)
        let client = ServiceClient(requirement: nil, timeout: .seconds(10), log: EventLog(sinks: [])) {
            let new = NSXPCConnection(listenerEndpoint: endpoint.withLockUnchecked { $0 })
            connection.withLockUnchecked { $0 = new }
            return new
        }
        let file = harness.folder.appending(path: "input")
        try Data("text".utf8).write(to: file)
        let source = try FileHandle(forReadingFrom: file)
        await #expect(throws: CodedError(.serviceCrashed)) {
            try await client.perform(.convert, on: source, declared: .txt, output: .md)
        }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func wronglySignedPeerIsRefused() async throws {
        let called = OSAllocatedUnfairLock(initialState: false)
        let handler: ServiceHost.Handler = { _, sources, _ in called.withLock { $0 = true }; return echo(sources) }
        let other = "identifier \"not.this.process\""
        let byService = try Harness(timeout: .seconds(2), serviceRequirement: other, handler: handler)
        await #expect(throws: CodedError.self) { try await byService.perform() }
        #expect(!called.withLock { $0 })
        let byClient = try Harness(timeout: .seconds(2), clientRequirement: other, handler: handler)
        await #expect(throws: CodedError.self) { try await byClient.perform() }
    }

    private func waitForExit(_ harness: Harness) async throws -> Bool {
        for _ in 0..<200 where harness.exits.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return harness.exits.withLock { $0 } > 0
    }

    @Test func serviceExitsOnlyAfterItWasIdle() async throws {
        let harness = try Harness { _, sources, _ in echo(sources) }
        for _ in 0..<5 {
            try await harness.perform()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(harness.exits.withLock { $0 } == 0)
        #expect(try await waitForExit(harness))
    }

    @Test func abandonedParserThatIgnoresCancellationEndsTheProcess() async throws {
        let isStuck = OSAllocatedUnfairLock(initialState: true)
        let harness = try Harness(timeout: .milliseconds(50)) { _, sources, _ in
            while isStuck.withLock({ $0 }) { await Task.yield() }
            return echo(sources)
        }
        await #expect(throws: CodedError(.serviceTimeout)) { try await harness.perform() }
        #expect(try await waitForExit(harness))
        isStuck.withLock { $0 = false }
    }
}

@Suite struct WireTests {
    @Test func malformedMessagesAreRefused() throws {
        let valid = try Wire.encode(ServiceRequest(action: .convert, declared: .png, output: .jpg, trace: .root()))
        #expect(try Wire.request(valid).declared == .png)
        let text = String(decoding: valid, as: UTF8.self)
        let bad = [
            Data(), Data("[]".utf8), Data(count: Wire.maximumRequestBytes + 1),
            Data(text.replacing("\"version\":\(Wire.version)", with: "\"version\":1").utf8),
            Data(text.replacing("\"png\"", with: "\"exe\"").utf8),
            Data(text.replacing("convert", with: "delete").utf8)]
        for data in bad {
            #expect(throws: CodedError(.serviceProtocolError)) { try Wire.request(data) }
        }
        #expect(throws: CodedError(.serviceProtocolError)) { try Wire.response(Data()) }
    }

    @Test func toolRequestsAreCheckedAgain() throws {
        func request(_ action: ServiceAction, _ plan: ToolPlan?, others: [FileFormat] = [], password: String? = nil) throws -> ServiceRequest {
            try Wire.request(try Wire.encode(ServiceRequest(
                action: action, declared: .pdf, output: .pdf, others: others, plan: plan, password: password, trace: .root())))
        }
        #expect(try request(.tool, .merge, others: [.pdf], password: "p").others == [.pdf])
        #expect(throws: CodedError(.serviceProtocolError)) { try request(.tool, nil) }
        #expect(throws: CodedError(.serviceProtocolError)) { try request(.convert, .merge) }
        #expect(throws: CodedError(.serviceProtocolError)) { try request(.tool, .readQR, others: [.pdf]) }
        #expect(throws: CodedError(.serviceProtocolError)) {
            try request(.tool, .readQR, password: String(repeating: "a", count: Wire.maximumPasswordLength + 1))
        }
        #expect(throws: CodedError(.toolPlanInvalid)) { try request(.tool, .split(.every(0))) }
    }
}

@Suite struct QualityTests {
    @Test func onlyPossibleQualitiesPass() throws {
        for (quality, isValid) in [(nil, true), (0.05, true), (1, true), (0, false), (1.01, false), (-1, false)] as [(Double?, Bool)] {
            let data = try Wire.encode(ServiceRequest(action: .convert, declared: .png, output: .jpg, quality: quality, trace: .root()))
            if isValid { #expect(try Wire.request(data).quality == quality) } else {
                #expect(throws: CodedError(.serviceProtocolError)) { try Wire.request(data) }
            }
        }
    }
}

@Suite struct SeveralSourcesTests {
    private func send(_ texts: [String], handler: @escaping ServiceHost.Handler) async throws -> ServiceOutput {
        let harness = try Harness(handler: handler)
        let sources = try texts.map { text in
            let url = harness.folder.appending(path: UUID().uuidString)
            try Data(text.utf8).write(to: url)
            return (handle: try FileHandle(forReadingFrom: url), format: FileFormat.pdf)
        }
        return try await harness.client.perform(.merge, on: sources, output: .pdf, password: "secret")
    }

    @Test func allFilesArriveInOrder() async throws {
        let output = try await send(["one", "two", "three"]) { request, sources, _ in
            #expect(request.plan == .merge && request.others.count == 2 && request.password == "secret")
            let texts = try sources.map { try $0.readToEnd().map { String(decoding: $0, as: UTF8.self) } }
            #expect(texts == ["one", "two", "three"])
            return ServiceOutput(handle: sources[2], notices: [])
        }
        try output.handle.seek(toOffset: 0)
        #expect(try output.handle.readToEnd() == Data("three".utf8))
    }
}

@Suite struct EventGateTests {
    private let trace = TraceContext.root().child(job: JobID(1))
    private let sink = MemorySink()

    private func record(
        event: EventName = .stepFinished, level: LogLevel = .info, component: LogComponent = .intake,
        trace: TraceContext?, date: Date = Date()
    ) throws -> Data {
        try LogRecord(timestamp: date, level: level, event: event, component: component, trace: trace,
                      fields: LogFields(step: .inputSnapshot), environment: .current()).jsonLine()
    }

    @Test func hostileServiceCannotForgeEvents() throws {
        let other = TraceContext.root().child(job: JobID(1))
        let forged = [
            try record(event: .conversionCompleted, trace: trace.child()),
            try record(level: .error, trace: trace.child()),
            try record(component: .jobRunner, trace: trace.child()),
            try record(trace: other.child()),
            try record(trace: trace.child(job: JobID(2))),
            try record(trace: nil),
            try record(trace: trace.child(), date: .distantPast),
            Data("not json".utf8), Data(count: Wire.maximumMessageBytes + 1)]
        for data in forged {
            let sink = MemorySink()
            let gate = ServiceEventGate(trace: trace, log: EventLog(sinks: [sink]))
            gate.receive(data)
            gate.receive(data)
            #expect(sink.records.map(\.event) == [.serviceEventRejected])
        }
    }

    @Test func missingEventsAreReportedAndTheWaitIsBounded() async throws {
        let gate = ServiceEventGate(trace: trace, log: EventLog(sinks: [sink]))
        gate.receive(try record(trace: trace.child()))
        let start = ContinuousClock.now
        await gate.waitForEvents(.max)
        #expect(start.duration(to: .now) < .seconds(10))
        #expect(sink.records.map(\.event) == [.stepFinished, .recordsDropped])
        #expect(sink.records.last?.fields.recordCount == ServiceEventGate.maximumEvents - 1)
    }

    @Test func lateEventsAreAwaited() async throws {
        let gate = ServiceEventGate(trace: trace, log: EventLog(sinks: [sink]))
        let late = try record(trace: trace.child())
        let task = Task { try await Task.sleep(for: .milliseconds(50)); gate.receive(late) }
        await gate.waitForEvents(1)
        try await task.value
        #expect(sink.records.map(\.event) == [.stepFinished])
    }

    @Test func eventCountIsLimited() throws {
        let gate = ServiceEventGate(trace: trace, log: EventLog(sinks: [sink]))
        for _ in 0..<(ServiceEventGate.maximumEvents + 50) { gate.receive(try record(trace: trace.child())) }
        #expect(sink.records.count == ServiceEventGate.maximumEvents + 1)
    }
}
