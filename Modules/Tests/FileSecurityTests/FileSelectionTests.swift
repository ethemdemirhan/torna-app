import Foundation
import Observability
import Testing
@testable import FileSecurity

@Suite struct FileSelectionTests {
    private func tree(_ sandbox: Sandbox) throws -> URL {
        let top = sandbox.folder.appending(path: "top", directoryHint: .isDirectory)
        for folder in ["sub/deep", "Some.app/Contents", ".hidden"] {
            try FileManager.default.createDirectory(at: top.appending(path: folder), withIntermediateDirectories: true)
        }
        for file in ["b.png", "sub/a.jpg", "sub/deep/c.pdf", "note.xyz", ".DS_Store", "Some.app/Contents/x.png", ".hidden/y.png"] {
            try Data("x".utf8).write(to: top.appending(path: file))
        }
        let outside = sandbox.folder.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outside.appending(path: "secret.png"))
        try FileManager.default.createSymbolicLink(at: top.appending(path: "linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: top.appending(path: "link.png"), withDestinationURL: outside.appending(path: "secret.png"))
        return top
    }

    @Test func searchesSubfoldersButNeverFollowsLinks() throws {
        let sandbox = try Sandbox()
        let top = try tree(sandbox)
        var selection = try FileSelection([top])
        #expect(selection.items.map(\.url.lastPathComponent) == ["b.png", "a.jpg", "c.pdf"])
        #expect(selection.items.allSatisfy { $0.root == top })
        // note.xyz, .DS_Store, Some.app, .hidden, linked, link.png
        #expect(selection.skipped == 6)
        #expect(selection.outputs.contains(.docx) && selection.outputs.contains(.heic))
        selection.keepConvertible(to: .docx)
        #expect(selection.items.map(\.url.lastPathComponent) == ["c.pdf"])
        #expect(selection.skipped == 8)
    }

    @Test func directlySelectedFilesAllHaveToSupportTheFormat() throws {
        let sandbox = try Sandbox()
        let (image, sound) = (try sandbox.file("a.png"), try sandbox.file("b.wav"))
        #expect(try FileSelection([image, sound]).outputs.isEmpty)
        var selection = try FileSelection([image, try tree(sandbox)])
        #expect(selection.outputs == [.jpg, .heic, .tiff, .bmp, .webp, .avif, .pdf])
        selection.keepConvertible(to: .jpg)
        #expect(selection.items.map(\.url.lastPathComponent) == ["a.png", "b.png", "c.pdf"])
    }

    /// Refused later with a clear reason instead of being skipped silently.
    @Test func aSelectedLinkStaysInTheList() throws {
        let sandbox = try Sandbox()
        let top = try tree(sandbox)
        #expect(try FileSelection([top.appending(path: "link.png")]).items.count == 1)
        #expect(try FileSelection([top.appending(path: "linked")]).items.count == 1)
    }

    @Test func hugeFoldersAreRefused() throws {
        let sandbox = try Sandbox()
        var limits = Limits()
        limits.folderEntries = 3
        let top = try tree(sandbox)
        #expect(throws: CodedError(.inputTooManyFiles)) { try FileSelection([top], limits: limits) }
        #expect(try FileSelection([top], deadline: .now).items.isEmpty)
    }
}

@Suite struct PartTests {
    @Test func namesSortCorrectlyAndFitTheLimit() {
        let name = OutputName(sourceName: "book.pdf", format: .png)
        #expect(name.part(7, of: 120) == "book 007.png")
        #expect(name.folderCandidate(1) == "book" && name.folderCandidate(3) == "book 3")
        let long = OutputName(sourceName: String(repeating: "ğ", count: 300) + ".pdf", format: .png)
        #expect(long.part(1, of: 10).utf8.count <= 255 && long.part(1, of: 10).hasSuffix(" 01.png"))
    }

    @Test func aFailedFolderLeavesNothingBehind() throws {
        let sandbox = try Sandbox()
        let source = try FileAccess.open(try sandbox.file("source", Data("aaabbb".utf8)), maximumBytes: 100)
        let name = OutputName(sourceName: "book.pdf", format: .png)
        #expect(throws: CodedError(.outputTooLarge)) {
            try FileCommit.placeFolder(
                source.handle, parts: [3, 3], in: sandbox.folder, name: name, maximumBytes: 5, requireQuarantine: false)
        }
        #expect(throws: CodedError(.outputQuarantineMissing)) {
            try FileCommit.placeFolder(
                source.handle, parts: [3, 3], in: sandbox.folder, name: name, maximumBytes: 50, requireQuarantine: true)
        }
        #expect(try sandbox.names() == ["source"])
    }
}
