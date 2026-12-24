import FileSecurity
import Foundation
import Observability
import os
import Testing
@testable import Core

private struct OpenFolders: FolderAuthorizing {
    var declined = false
    func authorize(_ folder: URL) async throws -> FolderGrant {
        if declined { throw CancellationError() }
        return FolderGrant()
    }
}

private func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appending(path: "to"), withIntermediateDirectories: true)
    return root
}

@Suite struct FileActionsTests {
    private let sink = MemorySink()
    private var log: EventLog { EventLog(sinks: [sink]) }

    @Test func everyFileEndsOnceWithTheSharedResult() async {
        let files = [URL(filePath: "/tmp/private-name.png"), URL(filePath: "/tmp/b")]
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let actions = FileActions(folders: OpenFolders(), log: log)
        let good = await actions.perform(.copy, on: files, trace: .root()) { calls.withLock { $0 += 1 } }
        #expect(good.jobs.map(\.result) == [.completed, .completed])
        #expect(calls.withLock { $0 } == 1)
        let bad = await actions.perform(.airDrop, on: files, trace: .root()) { throw CodedError(.airDropFailed) }
        #expect(bad.jobs.map(\.result) == [.failed(.airDropFailed), .failed(.airDropFailed)])
        let ended = await actions.perform(.airDrop, on: files, trace: .root()) { throw CancellationError() }
        #expect(ended.jobs.map(\.result) == [.cancelled, .cancelled])
        for report in [good, bad, ended] {
            let records = sink.records.filter { $0.trace?.traceId == report.traceId }
            for number in 1...2 { #expect(records.count { $0.trace?.jobId?.number == number && $0.event.isTerminal } == 1) }
            #expect(records.first?.event == .operationStarted && records.last?.event == .operationFinished)
            #expect(records.allSatisfy { $0.fields.action != nil })
        }
        #expect(sink.records.count { $0.level == .error } == 2)
    }

    @Test func tooManyFilesAreRefusedBeforeTheEffect() async {
        var limits = Limits()
        limits.filesPerOperation = 1
        let report = await FileActions(folders: OpenFolders(), log: log, limits: limits)
            .perform(.copy, on: [URL(filePath: "/a"), URL(filePath: "/b")], trace: .root()) { Issue.record("must not run") }
        #expect(report.jobs.allSatisfy { $0.result == .failed(.inputTooManyFiles) })
    }

    @Test func moveReportsNewPlacesAndLeaksNoNames() async throws {
        let root = try temporaryRoot()
        let source = root.appending(path: "private-name.png")
        try Data("x".utf8).write(to: source)
        let report = await FileActions(folders: OpenFolders(), log: log)
            .move([source, root.appending(path: "missing.png")], trace: .root(), choose: { root.appending(path: "to") })
        #expect(report.jobs.map(\.result) == [.completed, .failed(.inputOpenFailed)])
        #expect(report.jobs.first?.output?.lastPathComponent == "private-name.png")
        #expect(!FileManager.default.fileExists(atPath: source.path))
        for record in sink.records {
            let line = String(decoding: try record.jsonLine(), as: UTF8.self)
            #expect(!line.contains("private-name") && !line.contains(root.lastPathComponent))
        }
        try FileManager.default.removeItem(at: root)
    }

    @Test(arguments: [true, false]) func decliningMovesNothing(atDestination: Bool) async throws {
        let root = try temporaryRoot()
        let source = root.appending(path: "a.png")
        try Data("x".utf8).write(to: source)
        let report = await FileActions(folders: OpenFolders(declined: !atDestination), log: log).move([source], trace: .root(), choose: {
            if atDestination { throw CancellationError() }
            return root.appending(path: "to")
        })
        #expect(report.jobs.map(\.result) == [.cancelled])
        #expect(FileManager.default.fileExists(atPath: source.path))
        try FileManager.default.removeItem(at: root)
    }

    /// Terminal runs a script it is given, so only folders may ever reach it.
    @Test func terminalOnlyGetsFolders() throws {
        let root = try temporaryRoot()
        let script = root.appending(path: "run.command")
        try Data("#!/bin/sh".utf8).write(to: script)
        let package = root.appending(path: "Tool.app")
        try FileManager.default.createDirectory(at: package.appending(path: "Contents"), withIntermediateDirectories: true)
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "to"))
        let path = root.standardizedFileURL.path
        let folders = try FileActions.terminalFolders(for: [script, package, link, root.appending(path: "gone.sh")])
        #expect(folders.map(\.standardizedFileURL.path) == [path])
        let inner = root.appending(path: "to", directoryHint: .isDirectory)
        #expect(try FileActions.terminalFolders(for: [inner]).map(\.lastPathComponent) == ["to"])
        #expect(throws: CodedError(.inputTooManyFiles)) {
            try FileActions.terminalFolders(for: (0..<11).map { URL(filePath: "/tmp/\($0)/x") })
        }
        try FileManager.default.removeItem(at: root)
    }
}

@Suite struct ShelfTests {
    @Test func keepsEachFileOnceAndRemovesOnlyReferences() {
        var shelf = Shelf()
        let (a, b, c) = (URL(filePath: "/tmp/a"), URL(filePath: "/tmp/b"), URL(filePath: "/tmp/c"))
        let fits = shelf.add([a, b, a, URL(filePath: "/tmp/x/../b")])
        #expect(fits)
        #expect(shelf.items.map(\.url) == [a, b])
        let id = shelf.items[0].id
        shelf.replace(a, with: c)
        #expect(shelf.items[0].id == id && shelf.items[0].url == c)
        shelf.remove([id])
        #expect(shelf.items.map(\.url) == [b])
    }

    @Test func resultsJoinTheirOriginals() {
        var shelf = Shelf()
        let (a, b, result) = (URL(filePath: "/tmp/a.jpg"), URL(filePath: "/tmp/b.jpg"), URL(filePath: "/tmp/a.png"))
        shelf.add([a, b])
        for _ in 0..<2 {
            let fits = shelf.addResult(result, of: a)
            #expect(fits && shelf.contains(result) && shelf.items.map(\.url) == [a, result, b])
        }
        // The original is not here, so neither is its result.
        shelf.addResult(URL(filePath: "/tmp/d.png"), of: URL(filePath: "/tmp/d.jpg"))
        #expect(shelf.items.count == 3)
        shelf.add((0..<Shelf.maximumItems).map { URL(filePath: "/tmp/\($0)") })
        let fits = shelf.addResult(URL(filePath: "/tmp/b.png"), of: b)
        #expect(!fits && shelf.items.count == Shelf.maximumItems)
    }

    @Test func hasALimit() {
        var shelf = Shelf()
        let fits = shelf.add((0...Shelf.maximumItems).map { URL(filePath: "/tmp/\($0)") })
        #expect(!fits)
        #expect(shelf.items.count == Shelf.maximumItems)
    }
}

/// Stands in for security-scoped bookmarks, which need the sandbox. The file number follows a moved file.
private let plain = BookmarkCoder(
    encode: { try $0.bookmarkData() },
    decode: { data in
        var isStale = false
        return (try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale), isStale)
    })

@MainActor
@Suite struct LibraryTests {
    private let sink = MemorySink()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")

    private func withStore(_ body: (UserDefaults, () -> LibraryStore) throws -> Void) throws {
        let name = "tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults) { LibraryStore(folder: folder, defaults: defaults, log: EventLog(sinks: [sink])) }
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    private func record(_ name: String = "a.png", at time: Double = 0) -> LibraryRecord {
        let source = FileReference(URL(filePath: "/tmp/\(name)"), coder: plain)
        return LibraryRecord(date: Date(timeIntervalSince1970: time), kind: .conversion(.jpg),
                             items: [.init(source: source, output: nil, isCompleted: true)])
    }

    @Test func keepsTheLastFiftyAcrossLaunches() throws {
        try withStore { _, open throws in
            let store = open()
            for number in 0..<55 { store.add(record(at: Double(number))) }
            let again = open()
            #expect(again.records == store.records)
            #expect(again.records.count == 50 && again.records.first?.date == Date(timeIntervalSince1970: 54))
        }
    }

    @Test func onlyTheUserCanReadTheFile() throws {
        try withStore { _, open throws in
            open().add(record())
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["library.json"])
            let mode = { (url: URL) in try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
            #expect(try mode(folder) == 0o700)
            #expect(try mode(folder.appending(path: "library.json")) == 0o600)
        }
    }

    @Test func removingEverythingDeletesTheFile() throws {
        try withStore { _, open throws in
            let store = open()
            store.add(record())
            store.add(record("b.png"))
            store.remove(store.records[0].id)
            #expect(open().records.map { $0.items[0].source?.name } == ["a.png"])
            store.removeAll()
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "library.json").path))
        }
    }

    @Test func switchedOffRecordsNothing() throws {
        try withStore { _, open throws in
            let store = open()
            #expect(store.isEnabled)
            store.isEnabled = false
            store.add(record())
            #expect(store.records.isEmpty && !open().isEnabled)
            #expect(sink.records.map(\.event) == [.historyChanged])
        }
    }

    @Test func aDamagedFileStartsEmptyAndIsReported() throws {
        try withStore { _, open throws in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{broken".utf8).write(to: folder.appending(path: "library.json"))
            #expect(open().records.isEmpty)
            #expect(sink.records.map(\.event) == [.libraryReadFailed])
        }
    }

    @Test func movedAndDeletedFilesAreRecognized() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (old, new) = (folder.appending(path: "old.txt"), folder.appending(path: "new.txt"))
        try Data("x".utf8).write(to: old)
        let reference = FileReference(old, coder: plain)
        guard case .present = reference.locate(coder: plain) else {
            Issue.record("must be present")
            return
        }
        try FileManager.default.moveItem(at: old, to: new)
        guard case .moved(let found) = reference.locate(coder: plain) else {
            Issue.record("must be moved")
            return
        }
        #expect(found.lastPathComponent == "new.txt")
        try FileManager.default.removeItem(at: folder)
        #expect(reference.locate(coder: plain) == .missing)
    }

    @Test func searchFollowsTheLanguage() {
        #expect(record("ISPARTA.png").matches("ısparta", locale: Locale(identifier: "tr")))
        #expect(record("Photo.png").matches("photo", locale: Locale(identifier: "en")))
        #expect(!record("Photo.png").matches("other", locale: Locale(identifier: "en")))
        #expect(record().matches("", locale: Locale(identifier: "en")))
    }
}

@Suite struct PreviewFileTests {
    private struct Fake: PreviewService {
        let answer: Data
        func pages(_ source: FileHandle, password: String?) async throws -> (handle: FileHandle, parts: [Int64]) {
            (source, [Int64(try FileAccess.regularFileSize(source))])
        }

        func preview(_ source: FileHandle, format: FileFormat, password: String?) async throws -> FileHandle {
            let url = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
            try answer.write(to: url)
            defer { do { try FileManager.default.removeItem(at: url) } catch { Issue.record("cleanup failed") } }
            return try FileHandle(forReadingFrom: url)
        }
    }

    private func load(_ name: String, _ answer: Data) async throws -> (Result<RawPicture, CodedError>, [LogRecord]) {
        let sink = MemorySink()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(name)")
        try Data("x".utf8).write(to: url)
        let result = await PreviewFile(service: Fake(answer: answer), log: EventLog(sinks: [sink])).load(url)
        try FileManager.default.removeItem(at: url)
        return (result, sink.records)
    }

    @Test func returnsCheckedPixels() async throws {
        let picture = RawPicture(width: 1, height: 1, pixels: Data([1, 2, 3, 4]))
        let (result, records) = try await load("a.png", picture.encoded())
        #expect(result == .success(picture))
        #expect(records.filter { $0.event.isTerminal }.map(\.event) == [.previewCompleted])
    }

    @Test func refusesWrongAnswersAndUnknownTypes() async throws {
        #expect(try await load("a.png", Data("junk".utf8)).0 == .failure(CodedError(.serviceProtocolError)))
        #expect(try await load("a.xyz", Data()).0 == .failure(CodedError(.previewUnavailable)))
    }
}
