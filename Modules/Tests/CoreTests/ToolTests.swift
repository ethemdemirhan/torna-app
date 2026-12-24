import FileSecurity
import Foundation
import Observability
import os
import Testing
import ToolPlan
@testable import Core

/// Answers with fixed content and remembers what it was asked.
private final class FakeTools: ToolService {
    struct Call: Equatable { let tool: Tool; let contents: [String]; let output: FileFormat; let password: String? }
    private let state = OSAllocatedUnfairLock(initialState: [Call]())
    private let answer: @Sendable (Int) throws -> (text: String, parts: [Int64])
    var calls: [Call] { state.withLock { $0 } }

    init(_ answer: @escaping @Sendable (Int) throws -> (text: String, parts: [Int64]) = { _ in ("result", []) }) { self.answer = answer }

    func apply(
        _ plan: ToolPlan, on sources: [(handle: FileHandle, format: FileFormat)], to output: FileFormat, password: String?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConvertedFile {
        let contents = try sources.map { String(decoding: try $0.handle.readToEnd() ?? Data(), as: UTF8.self) }
        let number = state.withLock { $0.append(Call(tool: plan.tool, contents: contents, output: output, password: password)); return $0.count }
        let answer = try answer(number)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(answer.text.utf8).write(to: file)
        defer { do { try FileManager.default.removeItem(at: file) } catch { Issue.record("cleanup failed") } }
        progress(0.5)
        return ConvertedFile(handle: try FileHandle(forReadingFrom: file), parts: answer.parts, notices: [])
    }
}

@Suite struct RunToolTests {
    private let sink = MemorySink()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")

    private func withFiles(_ names: [String], _ body: ([URL]) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = try names.map { name in
            let url = folder.appending(path: name)
            try Data("content of \(name)".utf8).write(to: url)
            return url
        }
        try await body(urls)
        #expect(try urls.map { try String(contentsOf: $0, encoding: .utf8) } == names.map { "content of \($0)" })
        try FileManager.default.removeItem(at: folder)
    }

    private func tool(_ service: FakeTools, _ folders: FakeFolders = FakeFolders()) -> RunTool {
        RunTool(service: service, folders: folders, log: EventLog(sinks: [sink]))
    }

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }

    @Test func resultsGoToTheChosenFolder() async throws {
        try await withFiles(["a.pdf", "b.pdf"]) { urls in
            let chosen = folder.appending(path: "chosen")
            try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
            let report = await tool(FakeTools()).run(.merge, on: urls, saveIn: chosen)
            #expect(report.jobs.map(\.result) == [.completed])
            let (beside, inside) = (try names(), try FileManager.default.contentsOfDirectory(atPath: chosen.path))
            #expect(beside == ["a.pdf", "b.pdf", "chosen"] && inside.count == 1)
        }
    }

    @Test func joinedFilesAreOneJob() async throws {
        try await withFiles(["b.pdf", "a.pdf"]) { urls in
            let service = FakeTools()
            let report = await tool(service).run(.merge, on: urls, password: "p")
            #expect(report.jobs.map(\.result) == [.completed])
            #expect(service.calls == [.init(tool: .merge, contents: ["content of b.pdf", "content of a.pdf"], output: .pdf, password: "p")])
            let left = try names()
            #expect(left == ["a.pdf", "b 2.pdf", "b.pdf"])
        }
        let events = sink.records.map(\.event)
        #expect(events.count { $0 == .toolCompleted } == 1 && events.first == .operationStarted && events.last == .operationFinished)
        #expect(sink.records.first { $0.event == .toolCompleted }?.fields.tool == .merge)
        #expect(Set(sink.records.compactMap(\.trace?.traceId)).count == 1)
        let text = try sink.records.map { String(decoding: try $0.jsonLine(), as: UTF8.self) }.joined()
        #expect(!text.contains("password") && !text.contains("a.pdf") && !text.contains(folder.lastPathComponent))
    }

    @Test func otherToolsGiveEveryFileItsOwnJob() async throws {
        try await withFiles(["a.png", "b.png", "c.txt"]) { urls in
            let folders = FakeFolders()
            let service = FakeTools { if $0 == 1 { throw CodedError(.compressionNoGain) }; return ("small", []) }
            let report = await tool(service, folders).run(.compress(.quality(0.5)), on: urls)
            #expect(report.jobs.map(\.result) == [.failed(.compressionNoGain), .completed, .failed(.inputTypeUnsupported)])
            #expect(service.calls.map(\.output) == [.jpg, .jpg])
            #expect(folders.asked.count == 1 && folders.released == 1)
            let left = try names()
            #expect(left == ["a.png", "b.jpg", "b.png", "c.txt"])
        }
    }

    @Test func partsBecomeAFolderOnlyWhereExpected() async throws {
        try await withFiles(["a.pdf"]) { urls in
            let service = FakeTools { _ in ("onetwo", [3, 3]) }
            #expect(await tool(service).run(.split(.every(1)), on: urls).jobs.map(\.result) == [.completed])
            let parts = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "a").path)
            #expect(parts.count == 2)
            #expect(await tool(service).run(.organize([PagePlan(number: 1)]), on: urls).jobs.map(\.result) == [.failed(.serviceProtocolError)])
        }
    }

    @Test func movieToolsKeepTheirRules() async throws {
        try await withFiles(["a.mov", "b.wav"]) { urls in
            let parts = FakeTools { _ in ("onetwo", [3, 3]) }
            #expect(await tool(parts).run(.splitMedia([1]), on: [urls[0]]).jobs.map(\.result) == [.completed])
            #expect(await tool(parts).run(.mute, on: [urls[0]]).jobs.map(\.result) == [.failed(.serviceProtocolError)])
            let one = FakeTools()
            #expect(await tool(one).run(.snapshot(1), on: [urls[0]]).jobs.first?.output?.lastPathComponent == "a.png")
            #expect(await tool(one).run(.compress(.quality(0.5)), on: [urls[1]]).jobs.first?.output?.lastPathComponent == "b.m4a")
            #expect(await tool(one).run(.split(.every(1)), on: [urls[0]]).jobs.map(\.result) == [.failed(.inputTypeUnsupported)])
        }
    }

    @Test func aDeclinedFolderCancels() async throws {
        try await withFiles(["a.png"]) { urls in
            let service = FakeTools()
            let report = await tool(service, FakeFolders(declined: [folder.lastPathComponent])).run(.crop(.full), on: urls)
            #expect(report.jobs.map(\.result) == [.cancelled] && service.calls.isEmpty)
        }
    }

    @Test func inspectingWritesNothing() async throws {
        try await withFiles(["a.png"]) { urls in
            let service = FakeTools { $0 == 1 ? ("{\"entries\":[{\"name\":\"QR\",\"value\":\"x\"}],\"fields\":{},\"hasLocation\":false}", []) : ("junk", []) }
            let tool = tool(service)
            guard case .success(let report) = await tool.inspect(.readQR, urls[0]) else { return #expect(Bool(false)) }
            #expect(report.entries.map(\.value) == ["x"])
            let left = try names()
            #expect(left == ["a.png"])
            guard case .failure(let error) = await tool.inspect(.readQR, urls[0]) else { return #expect(Bool(false)) }
            #expect(error == CodedError(.serviceProtocolError))
        }
        #expect(sink.records.count { $0.event == .toolCompleted } == 1 && sink.records.count { $0.event == .toolFailed } == 1)
    }
}
