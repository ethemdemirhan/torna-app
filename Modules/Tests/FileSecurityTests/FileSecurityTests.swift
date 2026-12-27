import Foundation
import Observability
import os
import Testing
@testable import FileSecurity

/// A private folder that is removed after the test.
final class Sandbox {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    func file(_ name: String, _ data: Data = Data("content".utf8)) throws -> URL {
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
}

@Suite struct FileAccessTests {
    @Test func opensRegularFile() throws {
        let sandbox = try Sandbox()
        let opened = try FileAccess.open(try sandbox.file("a.txt"), maximumBytes: 7)
        #expect(opened.byteCount == 7)
        #expect(!opened.isQuarantined)
    }

    @Test func rejectsWhatIsNotAPlainFile() throws {
        let sandbox = try Sandbox()
        let target = try sandbox.file("a.txt")
        let link = sandbox.folder.appending(path: "link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let pipe = sandbox.folder.appending(path: "pipe.txt")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        let cases: [(URL, ErrorCode)] = [
            (link, .inputSymlinkRejected), (pipe, .inputNotRegularFile), (sandbox.folder, .inputNotRegularFile),
            (try sandbox.file("empty.txt", Data()), .inputEmpty), (sandbox.folder.appending(path: "none"), .inputOpenFailed)]
        for (url, code) in cases {
            #expect(throws: CodedError(code)) { try FileAccess.open(url, maximumBytes: 100) }
        }
        #expect(throws: CodedError(.inputTooLarge)) { try FileAccess.open(target, maximumBytes: 6) }
    }

    @Test func replacingThePathAfterOpeningHasNoEffect() throws {
        let sandbox = try Sandbox()
        let url = try sandbox.file("a.txt", Data("original".utf8))
        let opened = try FileAccess.open(url, maximumBytes: 100)
        try FileManager.default.removeItem(at: url)
        try Data("attacker".utf8).write(to: url)
        #expect(try FileAccess.read(opened.handle, at: 0, count: 100) == Data("original".utf8))
    }

    @Test func detectsQuarantine() throws {
        let sandbox = try Sandbox()
        let url = try sandbox.file("a.txt")
        let value = Array("0083;00000000;Test;".utf8)
        #expect(setxattr(url.path, "com.apple.quarantine", value, value.count, 0, 0) == 0)
        #expect(try FileAccess.open(url, maximumBytes: 100).isQuarantined)
    }
}

@Suite struct TypeValidationTests {
    private func box(_ brand: String) -> Data { Data([0, 0, 0, 0x18]) + Data("ftyp\(brand)".utf8) }

    @Test func recognisesFirstGroup() {
        let cases: [(Data, Set<FileFormat>)] = [
            (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), [.png]),
            (Data([0xFF, 0xD8, 0xFF, 0xE0]), [.jpg]),
            (Data([0x49, 0x49, 0x2A, 0x00]), [.tiff]), (Data([0x4D, 0x4D, 0x00, 0x2A]), [.tiff]),
            (Data("BM".utf8) + Data([1, 0, 0, 0]) + Data(count: 20), [.bmp]),
            (Data("%PDF-1.7".utf8), [.pdf]),
            (Data("RIFF".utf8) + Data(count: 4) + Data("WAVE".utf8), [.wav]),
            (Data("FORM".utf8) + Data(count: 4) + Data("AIFF".utf8), [.aiff]),
            (box("qt  "), [.mov]), (box("heic"), [.heic]), (box("M4A "), [.m4a]), (box("isom"), [.mp4, .m4a]),
            (Data("fLaC".utf8), [.flac]), (Data("ID3".utf8) + [4, 0] + Data(count: 8), [.mp3]), (Data([0xFF, 0xFB, 0x90, 0]), [.mp3]),
            (Data("OggS".utf8) + Data(count: 24) + Data("OpusHead".utf8), [.ogg, .opus]),
            (Data("OggS".utf8) + Data(count: 24) + [1] + Data("vorbis".utf8), [.ogg]), (Data("ID3 is a tag".utf8), [.txt, .md]),
            (Data("RIFF".utf8) + Data(count: 4) + Data("WEBP".utf8), [.webp]), (Data("GIF89a".utf8), [.gif]),
            (box("avif"), [.avif]), (box("mif1"), [.heic, .avif]),
            (Data("# Başlık\n".utf8), [.txt, .md]),
        ]
        for (data, formats) in cases { #expect(TypeValidation.detect(data) == formats) }
    }

    @Test func rejectsUnknownContent() {
        for data in [Data(), Data([0, 1, 2]), Data([0xC3]), Data("OggS".utf8) + Data(count: 24) + Data("Speex".utf8), Data("MZ\0\0".utf8), box("evil"), Data("a\u{1B}[31m".utf8)] {
            #expect(TypeValidation.detect(data).isEmpty)
        }
    }

    @Test func textMayBeCutInsideACharacter() {
        let text = Data((String(repeating: "a", count: 4_095) + "ş").utf8)
        #expect(TypeValidation.detect(text) == [.txt, .md])
    }

    @Test func wrongExtensionIsRejected() throws {
        let sandbox = try Sandbox()
        let opened = try FileAccess.open(try sandbox.file("a.png", Data("%PDF-1.7".utf8)), maximumBytes: 100)
        #expect(throws: CodedError(.inputTypeMismatch)) { try TypeValidation.validate(opened.handle, declared: .png) }
        #expect(throws: CodedError(.inputTypeMismatch)) { try TypeValidation.validate(opened.handle, declared: .docx) }
        try TypeValidation.validate(opened.handle, declared: .pdf)
    }
}

@Suite struct PrivateStorageTests {
    @Test func folderIsPrivateAndAlwaysRemoved() async throws {
        let sandbox = try Sandbox()
        let storage = PrivateStorage(root: sandbox.folder.appending(path: "work"))
        try await storage.withFolder { folder in
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
        }
        for error in [CodedError(.internalError), CancellationError()] as [any Error] {
            await #expect(throws: (any Error).self) { try await storage.withFolder { _ in throw error } }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.root.path).isEmpty)
    }

    @Test func leftoversAreRemovedAtLaunch() throws {
        let sandbox = try Sandbox()
        let storage = PrivateStorage(root: sandbox.folder)
        _ = try sandbox.file("leftover")
        #expect(try storage.claim().removed == 1)
        #expect(try storage.claim().removed == 0)
    }

    /// A lock belongs to the opened folder, so a second claim behaves like one from another process.
    @Test func filesOfARunningCopyAreKept() async throws {
        let sandbox = try Sandbox()
        let storage = PrivateStorage(root: sandbox.folder)
        var running: PrivateStorage.Claim? = try storage.claim()
        #expect(running?.removed == 0)
        try await storage.withFolder { folder in
            let second = try storage.claim()
            #expect(second.removed == 0)
            #expect(FileManager.default.fileExists(atPath: folder.path))
        }
        _ = try sandbox.file("leftover")
        running = nil
        #expect(try storage.claim().removed == 1)
    }

    @Test func snapshotIsIndependentAndLimited() throws {
        let sandbox = try Sandbox()
        let url = try sandbox.file("a.txt", Data("original".utf8))
        let source = try FileAccess.open(url, maximumBytes: 100)
        let work = sandbox.folder.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let copy = try PrivateStorage.snapshot(source.handle, into: work, format: .txt, maximumBytes: 8)
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: Data("changed!".utf8))
        #expect(try FileAccess.read(copy.handle, at: 0, count: 100) == Data("original".utf8))
        #expect(throws: CodedError(.inputTooLarge)) {
            try PrivateStorage.snapshot(source.handle, into: work, format: .txt, maximumBytes: 7)
        }
    }
}

@Suite struct OutputNameTests {
    private func name(_ source: String) -> String { OutputName(sourceName: source, format: .jpg).candidate(1) }

    @Test func buildsNames() {
        #expect(name("photo.png") == "photo.jpg")
        #expect(OutputName(sourceName: "photo.png", format: .jpg).candidate(2) == "photo 2.jpg")
        #expect(OutputName(sourceName: "a.b.TAR.gz", format: .zip).candidate(1) == "a.b.zip")
        #expect(OutputName(sourceName: "a.zip", format: .gz).candidate(2) == "a 2.tar.gz")
        #expect(name("İğne ışık.png") == "İğne ışık.jpg")
        #expect(name("👩‍🚀.png") == "👩‍🚀.jpg")
    }

    @Test func neutralisesHostileNames() {
        #expect(name("photo\u{202E}gpj.exe") == "photogpj.jpg")
        #expect(name("a\nb\u{0}c\u{200B}.png") == "abc.jpg")
        #expect(name("a:b.png") == "a-b.jpg")
        #expect(name("..hidden.png") == "hidden.jpg")
        #expect(name("   .png") == "file.jpg")
        #expect(!name("../../etc/passwd").contains("/"))
    }

    @Test func staysWithinTheNameLimit() {
        let long = OutputName(sourceName: String(repeating: "ş", count: 300) + ".png", format: .jpg)
        for number in [1, 999] {
            #expect(long.candidate(number).utf8.count <= 255)
            #expect(long.candidate(number).hasSuffix(".jpg"))
        }
    }
}

@Suite struct FileCommitTests {
    private let name = OutputName(sourceName: "photo.png", format: .jpg)

    private func source(_ sandbox: Sandbox, _ text: String = "new") throws -> FileHandle {
        try FileHandle(forReadingFrom: try sandbox.file("source", Data(text.utf8)))
    }
    private func output(_ sandbox: Sandbox) throws -> URL {
        let folder = sandbox.folder.appending(path: "out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test func neverReplacesAnExistingFile() throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        let existing = folder.appending(path: "photo.jpg")
        try Data("old".utf8).write(to: existing)
        let placed = try FileCommit.place(
            try source(sandbox), in: folder, name: name, maximumBytes: 10, requireQuarantine: false)
        #expect(placed.url.lastPathComponent == "photo 2.jpg")
        #expect(placed.isAtomic)
        #expect(try Data(contentsOf: existing) == Data("old".utf8))
        #expect(try Data(contentsOf: placed.url) == Data("new".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func parallelCommitsGetDifferentNames() async throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        let source = try source(sandbox)
        let names = try await withThrowingTaskGroup(of: String.self) { [name] group in
            for _ in 0..<20 {
                group.addTask {
                    try FileCommit.place(source, in: folder, name: name, maximumBytes: 10, requireQuarantine: false)
                        .url.lastPathComponent
                }
            }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(names.count == 20)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 20)
    }

    @Test func worksWithoutExclusiveRename() throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        let existing = folder.appending(path: "photo.jpg")
        try Data("old".utf8).write(to: existing)
        let placed = try FileCommit.place(
            try source(sandbox), in: folder, name: name, maximumBytes: 10, requireQuarantine: false
        ) { _, _, _ in ENOTSUP }
        #expect(!placed.isAtomic)
        #expect(placed.url.lastPathComponent == "photo 2.jpg")
        #expect(try Data(contentsOf: placed.url) == Data("new".utf8))
        #expect(try Data(contentsOf: existing) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func failuresLeaveNothingBehind() throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        let source = try source(sandbox, "too long")
        #expect(throws: CodedError(.outputTooLarge)) {
            try FileCommit.place(source, in: folder, name: name, maximumBytes: 3, requireQuarantine: false)
        }
        // The test process is not sandboxed, so new files carry no quarantine mark.
        #expect(throws: CodedError(.outputQuarantineMissing)) {
            try FileCommit.place(source, in: folder, name: name, maximumBytes: 10, requireQuarantine: true)
        }
        #expect(throws: CodedError(.diskFull)) {
            try FileCommit.place(source, in: folder, name: name, maximumBytes: 10, requireQuarantine: false) { _, _, _ in ENOSPC }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    private func tree(_ sandbox: Sandbox, _ files: [(String, Int64)], _ text: String) throws -> (FileHandle, [Int64]) {
        // Written by hand, because the manifest refuses to exist with bad names.
        let entries = files.map { "{\"path\":\"\($0.0)\",\"byteCount\":\($0.1)}" }.joined(separator: ",")
        let manifest = "{\"files\":[\(entries)]}"
        return (try source(sandbox, manifest + text), [Int64(manifest.utf8.count), Int64(text.utf8.count)])
    }

    @Test func namelessContentIsCalledLikeItsArchive() throws {
        let sandbox = try Sandbox()
        let name = OutputName(sourceName: "notes.txt.gz", format: .gz)
        let root = try output(sandbox)
        for (isSingle, expected) in [(true, "notes.txt"), (false, "file")] {
            let (source, parts) = try tree(sandbox, [("file", 2)], "aa")
            let folder = root.appending(path: expected)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let placed = try FileCommit.placeTree(
                source, parts: parts, in: folder, name: name, limits: Limits(), namesSingleFile: isSingle, requireQuarantine: false)
            #expect(try FileManager.default.contentsOfDirectory(atPath: placed.url.path) == [expected])
        }
    }

    @Test func archivesBecomeOneNewFolder() throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        try FileManager.default.createDirectory(at: folder.appending(path: "photo"), withIntermediateDirectories: false)
        let (source, parts) = try tree(sandbox, [("a.txt", 2), ("in/deep/b.sh", 3), ("in/c", 0)], "aabbb")
        let placed = try FileCommit.placeTree(source, parts: parts, in: folder, name: name, limits: Limits(), requireQuarantine: false)
        #expect(placed.url.lastPathComponent == "photo 2" && placed.byteCount == 5)
        #expect(try Data(contentsOf: placed.url.appending(path: "a.txt")) == Data("aa".utf8))
        #expect(try Data(contentsOf: placed.url.appending(path: "in/c")).isEmpty)
        let script = placed.url.appending(path: "in/deep/b.sh")
        #expect(try Data(contentsOf: script) == Data("bbb".utf8))
        #expect(!FileManager.default.isExecutableFile(atPath: script.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["photo", "photo 2"])
    }

    /// The service could be taken over, so its answer is not trusted either.
    @Test(arguments: ["../evil", "/evil", "a/../../evil", "..", "", "a:b"]) func badNamesFromTheServiceAreRefused(_ bad: String) throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        let (source, parts) = try tree(sandbox, [("good", 1), (bad, 1)], "xy")
        #expect(throws: CodedError(.inputArchiveUnsafe)) {
            try FileCommit.placeTree(source, parts: parts, in: folder, name: name, limits: Limits(), requireQuarantine: false)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func wrongTreeSizesAndFailuresLeaveNothing() throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        for (files, text) in [([("a", Int64(5))], "x"), ([("a", 1)], "xyz"), ([("a", -1)], "x")] {
            let (source, parts) = try tree(sandbox, files, text)
            #expect(throws: CodedError.self) {
                try FileCommit.placeTree(source, parts: parts, in: folder, name: name, limits: Limits(), requireQuarantine: false)
            }
        }
        let (source, parts) = try tree(sandbox, [("in/a", 1)], "x")
        #expect(throws: CodedError(.outputQuarantineMissing)) {
            try FileCommit.placeTree(source, parts: parts, in: folder, name: name, limits: Limits(), requireQuarantine: true)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func deniedFolderIsReported() throws {
        let sandbox = try Sandbox()
        let folder = try output(sandbox)
        #expect(chmod(folder.path, 0o500) == 0)
        #expect(throws: CodedError(.outputFolderDenied)) {
            try FileCommit.place(try source(sandbox), in: folder, name: name, maximumBytes: 10, requireQuarantine: false)
        }
        #expect(chmod(folder.path, 0o700) == 0)
    }
}

@Suite struct PeerRequirementTests {
    @Test func pinsIdentifierAndTeam() {
        #expect(PeerRequirement.requirement(identifier: "a.b", team: nil) == "identifier \"a.b\"")
        #expect(PeerRequirement.requirement(identifier: "a.b", team: "ABCDE12345")
            == "identifier \"a.b\" and anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
    }

    @Test func refusesValuesThatCouldChangeTheExpression() {
        #expect(PeerRequirement.requirement(identifier: "a\" or true", team: nil) == nil)
        #expect(PeerRequirement.requirement(identifier: "", team: nil) == nil)
        #expect(PeerRequirement.requirement(identifier: "a.b", team: "A\" or \"1") == nil)
    }
}

@Suite struct FormatCatalogTests {
    @Test func onlyTextFromPDFNeedsRecognition() {
        let outputs = FormatCatalog.outputs(for: .pdf).filter { FormatCatalog.recognizesText(from: .pdf, to: $0) }
        #expect(outputs == [.txt, .docx, .md, .xlsx, .epub])
        #expect(!FormatCatalog.recognizesText(from: .docx, to: .md) && !FormatCatalog.recognizesText(from: nil, to: .md))
    }

    @Test func offersOnlyWhatEveryFileSupports() {
        #expect(FormatCatalog.outputs(for: [.png]) == [.jpg, .heic, .tiff, .bmp, .webp, .avif, .pdf])
        #expect(FormatCatalog.outputs(for: [.png, .png]) == [.jpg, .heic, .tiff, .bmp, .webp, .avif, .pdf])
        #expect(FormatCatalog.outputs(for: [.png, .pdf]) == [.jpg])
        #expect(FormatCatalog.outputs(for: [.png, .mov]).isEmpty)
        #expect(FormatCatalog.anyOutputs(for: [.wav, .png, .wav]) == [.jpg, .heic, .tiff, .bmp, .webp, .avif, .pdf, .m4a, .aiff, .mp3, .flac, .ogg, .opus])
        #expect(FormatCatalog.outputs(for: [.png, nil]).isEmpty)
        #expect(FormatCatalog.outputs(for: [nil, .png]).isEmpty)
        #expect(FormatCatalog.outputs(for: []).isEmpty)
    }

    @Test func neverOffersTheSameFormat() {
        for format in FileFormat.allCases { #expect(!FormatCatalog.outputs(for: format).contains(format)) }
    }
}

@MainActor
@Suite struct FolderStoreTests {
    /// Stores plain paths. "gone" cannot be resolved and "stale" asks to be renewed.
    private let coder = BookmarkCoder(
        encode: { Data($0.path.replacing("stale", with: "fresh").utf8) },
        decode: { data in
            let path = String(decoding: data, as: UTF8.self)
            if path.contains("gone") { throw CocoaError(.fileNoSuchFile) }
            return (URL(filePath: path), path.contains("stale"))
        })

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func remembersFoldersAndTheirChildren() throws {
        try withDefaults { defaults in
            let store = FolderStore(defaults: defaults, coder: coder)
            #expect(store.grant(covering: URL(filePath: "/x/a")) == nil)
            try store.remember(URL(filePath: "/x/a"))
            let reopened = FolderStore(defaults: defaults, coder: coder)
            #expect(reopened.grant(covering: URL(filePath: "/x/a"))?.path == "/x/a")
            #expect(reopened.grant(covering: URL(filePath: "/x/a/b/c"))?.path == "/x/a")
            #expect(reopened.grant(covering: URL(filePath: "/x/ab")) == nil)
            #expect(reopened.grant(covering: URL(filePath: "/x")) == nil)
            #expect(reopened.grant(covering: URL(filePath: "/x/a/../b")) == nil)
        }
    }

    @Test func forgetsDeletedAndRenewsStaleFolders() throws {
        try withDefaults { defaults in
            defaults.set([Data("/gone".utf8), Data("/stale".utf8)], forKey: FolderStore.allowedKey)
            #expect(FolderStore(defaults: defaults, coder: coder).grant(covering: URL(filePath: "/stale/a")) != nil)
            #expect(defaults.array(forKey: FolderStore.allowedKey) as? [Data] == [Data("/fresh".utf8)])
        }
    }

    @Test func forgetLeavesNothing() throws {
        try withDefaults { defaults in
            let store = FolderStore(defaults: defaults, coder: coder)
            try store.remember(URL(filePath: "/x/a"))
            store.forget()
            #expect(store.grant(covering: URL(filePath: "/x/a")) == nil)
            #expect(defaults.object(forKey: FolderStore.allowedKey) == nil)
        }
    }
}

@Suite struct MemoryGuardTests {
    @Test func measuresAndReports() async throws {
        #expect(MemoryGuard.footprint() > 1_000_000)
        await confirmation { confirm in
            await withCheckedContinuation { continuation in
                let once = OSAllocatedUnfairLock(initialState: false)
                let timer = MemoryGuard.start(maximumBytes: 1) {
                    if once.withLock({ value in defer { value = true }; return !value }) { continuation.resume() }
                }
                _ = Unmanaged.passRetained(timer as AnyObject)
            }
            confirm()
        }
    }
}
