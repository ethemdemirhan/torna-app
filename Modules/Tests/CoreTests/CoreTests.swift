import CryptoKit
import FileSecurity
import Foundation
import Observability
import os
import Testing
@testable import Core

final class MemorySink: LogSink {
    private let state = OSAllocatedUnfairLock(initialState: [LogRecord]())
    var records: [LogRecord] { state.withLock { $0 } }
    func write(_ record: LogRecord) -> Bool { state.withLock { $0.append(record) }; return true }
}

/// Returns the source itself as the result, after running `body`.
private struct FakeService: ConversionService {
    var body: @Sendable (Data) async throws -> Void = { _ in }
    var parts: [Int64] = []

    func convert(
        _ source: FileHandle, from input: FileFormat, to output: FileFormat, password: String?, quality: Double?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConvertedFile {
        try await body(try source.readToEnd() ?? Data())
        progress(0.5)
        return ConvertedFile(handle: source, parts: parts, notices: [.containsLocation])
    }
}

final class FakeFolders: FolderAuthorizing {
    private let state = OSAllocatedUnfairLock(initialState: (asked: [String](), released: 0))
    let declined: Set<String>
    var asked: [String] { state.withLock { $0.asked } }
    var released: Int { state.withLock { $0.released } }

    init(declined: Set<String> = []) { self.declined = declined }

    func authorize(_ folder: URL) async throws -> FolderGrant {
        state.withLock { $0.asked.append(folder.lastPathComponent) }
        if declined.contains(folder.lastPathComponent) { throw CancellationError() }
        return FolderGrant { [state] in state.withLock { $0.released += 1 } }
    }
}

private struct SystemFailure: Error {}

@Suite struct ConvertFilesTests {
    private let sink = MemorySink()
    private let root = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    private var log: EventLog { EventLog(sinks: [sink]) }

    private func withFiles(_ files: [String: String], _ body: ([String: URL]) async throws -> Void) async throws {
        var urls: [String: URL] = [:]
        for (path, content) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
            urls[path] = url
        }
        try await body(urls)
        try FileManager.default.removeItem(at: root)
    }

    private func names(_ folder: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appending(path: folder).path).sorted()
    }

    @Test func savesNextToTheSourceWithoutReplacingAnything() async throws {
        try await withFiles(["a/photo.png": "new", "a/photo.jpg": "old"]) { files in
            let source = try #require(files["a/photo.png"])
            let before = SHA256.hash(data: try Data(contentsOf: source))
            let report = await ConvertFiles(service: FakeService(), folders: FakeFolders(), log: log).run([SourceFile(.init(url: source))], to: .jpg)
            #expect(report.jobs.map(\.result) == [.completed])
            #expect(report.jobs.first?.notices == [.containsLocation])
            #expect(report.jobs.first?.output?.lastPathComponent == "photo 2.jpg")
            let lefta = try names("a")
            #expect(lefta == ["photo 2.jpg", "photo.jpg", "photo.png"])
            let old = try Data(contentsOf: root.appending(path: "a/photo.jpg"))
            #expect(old == Data("old".utf8))
            let after = try SHA256.hash(data: Data(contentsOf: source))
            #expect(after == before)
        }
    }

    @Test func oneFailureDoesNotStopOthersAndEachJobEndsOnce() async throws {
        try await withFiles(["a/1.png": "ok", "a/2.png": "bad", "a/3.xyz": "x", "a/4.mov": "x", "a/5.png": "ok"]) { files in
            let service = FakeService { if $0 == Data("bad".utf8) { throw SystemFailure() } }
            let updates = OSAllocatedUnfairLock(initialState: [String]())
            let trace = TraceContext.root()
            let report = await ConvertFiles(service: service, folders: FakeFolders(), log: log)
                .run(files.keys.sorted().compactMap { files[$0] }.map { SourceFile(.init(url: $0)) }, to: .jpg, trace: trace) { update in
                    updates.withLock {
                        switch update {
                        case .started(let index): $0.append("start \(index)")
                        case .progressed(let index, let fraction): $0.append("\(fraction) \(index)")
                        case .finished(let job): $0.append("end \(job.index)")
                        }
                    }
                }
            #expect(report.traceId == trace.traceId)
            #expect(report.jobs.map(\.result) == [
                .completed, .failed(.internalError), .failed(.inputTypeUnsupported),
                .failed(.conversionUnsupported), .completed])
            #expect(updates.withLock { $0 } == ["start 0", "0.5 0", "end 0", "start 1", "end 1", "start 2", "end 2", "start 3", "end 3", "start 4", "0.5 4", "end 4"])

            let records = sink.records
            #expect(records.allSatisfy { $0.trace?.traceId == trace.traceId })
            for number in 1...5 {
                #expect(records.count { $0.trace?.jobId?.number == number && $0.event.isTerminal } == 1)
            }
            #expect(records.count { $0.level == .error } == 3)
            let spans = Set(records.compactMap(\.trace?.spanId))
            for parent in records.compactMap(\.trace?.parentSpanId) { #expect(spans.contains(parent)) }
            #expect(records.last?.event == .operationFinished)
            #expect(records.last?.fields.completedCount == 2)
            #expect(records.last?.fields.failedCount == 3)
        }
    }

    @Test func eachFolderIsAskedOnceAndReleased() async throws {
        try await withFiles(["a/1.png": "x", "a/2.png": "x", "b/3.png": "x", "c/4.mov": "x"]) { files in
            let folders = FakeFolders(declined: ["b"])
            let report = await ConvertFiles(service: FakeService(), folders: folders, log: log)
                .run(files.keys.sorted().compactMap { files[$0] }.map { SourceFile(.init(url: $0)) }, to: .jpg)
            #expect(folders.asked == ["a", "b"])
            #expect(folders.released == 1)
            #expect(report.jobs.map(\.result) == [.completed, .completed, .cancelled, .failed(.conversionUnsupported)])
            let leftb = try names("b")
            #expect(leftb == ["3.png"])
        }
    }

    @Test func tooManyFilesAreRefusedOneByOne() async throws {
        try await withFiles(["a/1.png": "x", "a/2.png": "x"]) { files in
            var limits = Limits()
            limits.filesPerOperation = 1
            let report = await ConvertFiles(service: FakeService(), folders: FakeFolders(), log: log, limits: limits)
                .run(files.keys.sorted().compactMap { files[$0] }.map { SourceFile(.init(url: $0)) }, to: .jpg)
            #expect(report.jobs.map(\.result) == [.completed, .failed(.inputTooManyFiles)])
        }
    }

    @Test func symbolicLinkIsRefused() async throws {
        try await withFiles(["a/real.png": "x"]) { files in
            let link = root.appending(path: "a/link.png")
            let real = try #require(files["a/real.png"])
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            let report = await ConvertFiles(service: FakeService(), folders: FakeFolders(), log: log).run([SourceFile(.init(url: link))], to: .jpg)
            #expect(report.jobs.map(\.result) == [.failed(.inputSymlinkRejected)])
        }
    }

    @Test func logContainsNoNameOrPathOrContent() async throws {
        try await withFiles(["secret-folder/secret-name.png": "private-content", "secret-folder/other.xyz": "x"]) { files in
            let service = FakeService { _ in
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Users/secret-name"])
            }
            _ = await ConvertFiles(service: service, folders: FakeFolders(), log: log).run(files.values.map { SourceFile(.init(url: $0)) }, to: .jpg)
            let text = try sink.records.map { String(decoding: try $0.jsonLine(), as: UTF8.self) }.joined(separator: "\n")
            for secret in ["secret-name", "secret-folder", "private-content", "tests-", "xyz", NSUserName(), "/"] {
                #expect(!text.contains(secret), "log leaked \(secret)")
            }
        }
    }

    @Test func cancellationLeavesNoOutput() async throws {
        try await withFiles(["a/1.png": "x", "a/2.png": "x"]) { files in
            let convert = ConvertFiles(
                service: FakeService { _ in try await Task.sleep(for: .seconds(30)) }, folders: FakeFolders(), log: log)
            let sources = files.values.map { SourceFile(.init(url: $0)) }
            let task = Task { await convert.run(sources, to: .jpg) }
            try await Task.sleep(for: .milliseconds(50))
            task.cancel()
            #expect(await task.value.jobs.map(\.result) == [.cancelled, .cancelled])
            #expect(sink.records.count { $0.event == .conversionCancelled } == 2)
            #expect(!sink.records.contains { $0.level == .error })
            let lefta = try names("a")
            #expect(lefta == ["1.png", "2.png"])
        }
    }

    @Test func pagesBecomeOneFolder() async throws {
        try await withFiles(["a/book.pdf": "page1page22", "a/book/old.txt": "x"]) { files in
            let source = SourceFile(.init(url: try #require(files["a/book.pdf"])))
            let report = await ConvertFiles(service: FakeService(parts: [5, 6]), folders: FakeFolders(), log: log)
                .run([source], to: .png)
            #expect(report.jobs.first?.output?.lastPathComponent == "book 2")
            let pages = try names("a/book 2")
            #expect(pages == ["book 1.png", "book 2.png"])
            let second = try Data(contentsOf: root.appending(path: "a/book 2/book 2.png"))
            #expect(second == Data("page22".utf8))
            let old = try names("a/book")
            #expect(old == ["old.txt"])
        }
    }

    /// Sizes come from the service, which a hostile file may control.
    @Test(arguments: [[Int64](repeating: 1, count: 3_000), [5, 0], [5, -1], [.max, .max], [5, 60], [5, 5]])
    func impossiblePartsAreRefused(parts: [Int64]) async throws {
        try await withFiles(["a/book.pdf": "page1page22"]) { files in
            let source = SourceFile(.init(url: try #require(files["a/book.pdf"])))
            let report = await ConvertFiles(service: FakeService(parts: parts), folders: FakeFolders(), log: log)
                .run([source], to: .png)
            #expect(report.jobs.map(\.result) == [.failed(.serviceProtocolError)])
            let left = try names("a")
            #expect(left == ["book.pdf"])
        }
    }

    /// A pipe or a device in place of the result could block the app or never end.
    @Test func resultsThatAreNoFilesAreRefused() async throws {
        struct DeviceService: ConversionService {
            func convert(
                _ source: FileHandle, from input: FileFormat, to output: FileFormat, password: String?, quality: Double?,
                progress: @escaping @Sendable (Double) -> Void
            ) async throws -> ConvertedFile {
                ConvertedFile(handle: try FileHandle(forReadingFrom: URL(filePath: "/dev/zero")), notices: [])
            }
        }
        try await withFiles(["a/1.png": "x"]) { files in
            var limits = Limits()
            limits.imageBytes = 1_000
            let report = await ConvertFiles(service: DeviceService(), folders: FakeFolders(), log: log, limits: limits)
                .run([SourceFile(.init(url: try #require(files["a/1.png"])))], to: .jpg)
            #expect(report.jobs.map(\.result) == [.failed(.serviceProtocolError)])
            let left = try names("a")
            #expect(left == ["1.png"])
        }
    }

    @Test func resultsGoToTheChosenFolder() async throws {
        try await withFiles(["a/1.png": "x", "b/1.png": "y", "out/1.jpg": "old"]) { files in
            let folders = FakeFolders()
            let chosen = root.appending(path: "out", directoryHint: .isDirectory)
            let report = await ConvertFiles(service: FakeService(), folders: folders, log: log)
                .run(files.keys.sorted().prefix(2).compactMap { files[$0] }.map { SourceFile(.init(url: $0), saveIn: chosen) }, to: .jpg)
            #expect(report.jobs.compactMap(\.output?.lastPathComponent) == ["1 2.jpg", "1 3.jpg"])
            #expect(folders.asked == ["out"])
            let (sources, results) = (try names("a"), try names("out"))
            #expect(sources == ["1.png"])
            #expect(results == ["1 2.jpg", "1 3.jpg", "1.jpg"])
        }
    }

    @Test func droppedFolderIsAskedOnceForAllItsSubfolders() async throws {
        try await withFiles(["top/x/1.png": "x", "top/y/2.png": "x"]) { files in
            let selection = try FileSelection([root.appending(path: "top", directoryHint: .isDirectory)])
            let folders = FakeFolders()
            let report = await ConvertFiles(service: FakeService(), folders: folders, log: log)
                .run(selection.items.map { SourceFile($0) }, to: .jpg, skipped: 4)
            #expect(folders.asked == ["top"])
            #expect(report.jobs.map(\.result) == [.completed, .completed])
            let (x, y) = (try names("top/x"), try names("top/y"))
            #expect(x == ["1.jpg", "1.png"] && y == ["2.jpg", "2.png"])
            #expect(sink.records.first { $0.event == .operationStarted }?.fields.skippedCount == 4)
        }
    }

    /// Clipboard content may also be saved as it is, without the service.
    @Test func pastedContentIsSavedInTheChosenFolder() async throws {
        try await withFiles(["temp/Note.txt": "hello", "out/other.txt": "x"]) { files in
            let service = FakeService { _ in throw SystemFailure() }
            let source = SourceFile(pasted: try #require(files["temp/Note.txt"]), saveIn: root.appending(path: "out"))
            let report = await ConvertFiles(service: service, folders: FakeFolders(), log: log).run([source], to: .txt)
            #expect(report.jobs.map(\.result) == [.completed])
            let saved = try names("out")
            #expect(saved == ["Note.txt", "other.txt"])
        }
    }
}

@MainActor
@Suite struct AppPreferencesTests {
    @Test func choicesAreKeptAndDamagedOnesIgnored() throws {
        let name = "tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = AppPreferences(defaults: defaults)
        #expect(first.appearance == .system && first.qualities.isEmpty && first.logPolicy == .init())
        first.appearance = .dark
        first.qualities = [.jpg: 0.5, .mp3: 0.8, .heic: 0.35]
        first.logPolicy = .init(maximumFileBytes: 20_000_000, retentionDays: 7)
        let second = AppPreferences(defaults: defaults)
        #expect(second.appearance == .dark)
        // The usual quality of MP3 is not a choice, so a later version may change it.
        #expect(second.qualities == [.jpg: 0.5, .heic: 0.35])
        #expect(second.logPolicy == .init(maximumFileBytes: 20_000_000, retentionDays: 7))

        defaults.set("purple", forKey: AppPreferences.appearanceKey)
        defaults.set(["jpg": 7.0, "png": 0.5, "nonsense": 0.5, "webp": "x"], forKey: AppPreferences.qualityKey)
        defaults.set(-3, forKey: AppPreferences.retentionKey)
        defaults.set(999_999, forKey: AppPreferences.sizeKey)
        #expect(second.appearance == .system && second.qualities.isEmpty && second.logPolicy == .init())
    }
}
