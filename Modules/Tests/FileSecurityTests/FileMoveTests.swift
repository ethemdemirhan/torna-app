import Foundation
import Observability
import Testing
@testable import FileSecurity

@Suite struct FileMoveTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    private var from: URL { root.appending(path: "from") }
    private var to: URL { root.appending(path: "to") }

    private func withFolders(_ body: () throws -> Void) throws {
        for folder in [from, to] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try body()
        try FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, _ url: URL) throws -> URL {
        try Data(text.utf8).write(to: url)
        return url
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// Makes the rename fail as if the destination were on another volume.
    private func moveAcross(_ source: URL, beforeRemoval: () throws -> Void = {}) throws -> MovedFile {
        try FileMove.move(source, into: to, beforeRemoval: beforeRemoval) { _, _, _, _ in EXDEV }
    }

    @Test func movesWithoutReplacingAnything() throws {
        try withFolders {
            let source = try write("new", from.appending(path: "photo.jpg"))
            _ = try write("old", to.appending(path: "photo.jpg"))
            let moved = try FileMove.move(source, into: to)
            #expect(moved.url.lastPathComponent == "photo 2.jpg")
            #expect(!moved.lostAttributes)
            #expect(try names(from) == [])
            #expect(try Data(contentsOf: moved.url) == Data("new".utf8))
            #expect(try Data(contentsOf: to.appending(path: "photo.jpg")) == Data("old".utf8))
        }
    }

    @Test func movesFoldersAndEmptyFiles() throws {
        try withFolders {
            let folder = from.appending(path: "v1.2")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try write("x", folder.appending(path: "inner.txt"))
            #expect(try FileMove.move(folder, into: to).url.lastPathComponent == "v1.2")
            #expect(try names(to.appending(path: "v1.2")) == ["inner.txt"])
            let empty = try write("", from.appending(path: "empty"))
            #expect(try moveAcross(empty).url.lastPathComponent == "empty")
            #expect(try names(from) == [])
        }
    }

    @Test func refusesTheSameFolderAndItself() throws {
        try withFolders {
            let source = try write("x", from.appending(path: "a.txt"))
            #expect(throws: CodedError(.moveDestinationInvalid)) { try FileMove.move(source, into: from) }
            #expect(throws: CodedError(.moveDestinationInvalid)) { try FileMove.move(from, into: from) }
            let inner = from.appending(path: "inner")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            #expect(throws: CodedError(.moveDestinationInvalid)) { try FileMove.move(from, into: inner) }
            #expect(try names(from) == ["a.txt", "inner"])
        }
    }

    @Test func refusesLinksAndMissingFiles() throws {
        try withFolders {
            let target = try write("x", from.appending(path: "a.txt"))
            let link = from.appending(path: "link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(throws: CodedError(.inputSymlinkRejected)) { try FileMove.move(link, into: to) }
            #expect(throws: CodedError(.inputOpenFailed)) { try FileMove.move(from.appending(path: "none"), into: to) }
            #expect(try names(from) == ["a.txt", "link"])
        }
    }

    @Test func anotherVolumeGetsACheckedCopyWithItsAttributes() throws {
        try withFolders {
            let source = try write(String(repeating: "data", count: 600_000), from.appending(path: "big.bin"))
            let content = try Data(contentsOf: source)
            let date = Date(timeIntervalSince1970: 1_000_000_000)
            try FileManager.default.setAttributes([.modificationDate: date, .posixPermissions: 0o640], ofItemAtPath: source.path)
            #expect(setxattr(source.path, "com.example.tag", "blue", 4, 0, 0) == 0)
            _ = try write("old", to.appending(path: "big.bin"))
            let moved = try moveAcross(source)
            #expect(moved.url.lastPathComponent == "big 2.bin")
            #expect(try Data(contentsOf: moved.url) == content)
            let attributes = try FileManager.default.attributesOfItem(atPath: moved.url.path)
            #expect(attributes[.modificationDate] as? Date == date)
            #expect(attributes[.posixPermissions] as? Int == 0o640)
            #expect(getxattr(moved.url.path, "com.example.tag", nil, 0, 0, 0) == 4)
            #expect(try names(from) == [])
        }
    }

    @Test func aSourceChangedDuringTheMoveStays() throws {
        try withFolders {
            let source = try write("first", from.appending(path: "a.txt"))
            #expect(throws: CodedError(.moveSourceChanged)) {
                try moveAcross(source) { try Data("other content".utf8).write(to: source) }
            }
            #expect(try Data(contentsOf: source) == Data("other content".utf8))
            #expect(try names(to) == [])
        }
    }

    @Test func aSourceThatCannotBeRemovedLeavesNoCopy() throws {
        try withFolders {
            let source = try write("x", from.appending(path: "a.txt"))
            #expect(throws: CodedError(.moveSourceDenied)) {
                try moveAcross(source) { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: from.path) }
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: from.path)
            #expect(try names(from) == ["a.txt"])
            #expect(try names(to) == [])
        }
    }

    @Test func foldersDoNotCrossVolumes() throws {
        try withFolders {
            let folder = from.appending(path: "folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(throws: CodedError(.moveFolderUnsupported)) { try moveAcross(folder) }
            #expect(try names(from) == ["folder"])
        }
    }

    @Test func numbersGoBeforeTheExtension() {
        #expect(FileMove.candidate("a.tar.gz", 2, keepsExtension: true) == "a.tar 2.gz")
        #expect(FileMove.candidate(".profile", 2, keepsExtension: true) == ".profile 2")
        #expect(FileMove.candidate("v1.2", 3, keepsExtension: false) == "v1.2 3")
        let long = String(repeating: "ğ", count: 125) + ".txt"
        #expect(FileMove.candidate(long, 12, keepsExtension: true).utf8.count <= 255)
    }
}

@Suite struct RawPictureTests {
    private func read(_ data: Data, maximumSide: Int = 100) throws -> RawPicture {
        let url = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
        try data.write(to: url)
        let handle = try FileHandle(forReadingFrom: url)
        try FileManager.default.removeItem(at: url)
        return try RawPicture(reading: handle, maximumSide: maximumSide)
    }

    @Test func roundTrips() throws {
        let picture = RawPicture(width: 3, height: 2, pixels: Data((0..<24).map { UInt8($0) }))
        #expect(try read(picture.encoded()) == picture)
    }

    @Test func aHostileServiceCannotClaimAnotherSize() {
        let valid = RawPicture(width: 3, height: 2, pixels: Data(count: 24)).encoded()
        let huge = Data([255, 255, 255, 255, 255, 255, 255, 255])
        for data in [Data(), Data([1, 0]), valid.dropLast(), valid + [0], huge, Data(count: 8)] {
            #expect(throws: CodedError(.serviceProtocolError)) { try read(Data(data)) }
        }
        #expect(throws: CodedError(.serviceProtocolError)) { try read(valid, maximumSide: 2) }
    }
}
