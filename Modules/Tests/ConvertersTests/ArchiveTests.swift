import FileSecurity
import Foundation
import Observability
import Testing
@testable import Converters

/// The samples were written by the programs `tar` and `gzip` of macOS.
@Suite struct ArchiveTests {
    private let long = "klasör ğüş/" + String(repeating: "uzun", count: 30) + "/" + String(repeating: "ad", count: 40) + ".txt"

    private func sample(_ name: String, _ format: FileFormat) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: format.rawValue, subdirectory: "Samples"))
    }

    /// Names and contents, whatever the archive is.
    private func open(_ url: URL, _ format: FileFormat, limits: Limits = Limits()) throws -> (files: [String: Data], skipped: Int) {
        try TypeValidation.validate(FileHandle(forReadingFrom: url), declared: format)
        let fixture = try Fixture()
        let contents = try ArchiveTools.unpack(url, format, in: fixture.folder, limits: limits) { _ in }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path) == ["contents"])
        let data = try Data(contentsOf: contents.url)
        var result: [String: Data] = [:]
        var position = Int(contents.start)
        for file in contents.manifest.files {
            result[file.path.precomposedStringWithCanonicalMapping] = Data(data[position..<position + Int(file.byteCount)])
            position += Int(file.byteCount)
        }
        #expect(position == data.count)
        return (result, contents.skipped)
    }

    private func write(_ data: Data, _ fixture: Fixture) throws -> URL {
        try data.write(to: fixture.input)
        return fixture.input
    }

    private func convert(_ input: URL, _ from: FileFormat, _ to: FileFormat, _ fixture: Fixture) async throws -> (url: URL, notices: [ConversionNotice]) {
        let job = ConversionJob(input: input, inputFormat: from, output: to, folder: fixture.folder)
        let conversion = try await ArchiveConverter().convert(job)
        try await ArchiveConverter().verify(conversion, for: job)
        return (conversion.outputs[0], conversion.notices)
    }

    @Test(arguments: ["pax", "gnutar", "ustar"]) func filesOfTheSystemAreRead(_ name: String) throws {
        let (files, skipped) = try open(sample(name, .tar), .tar)
        #expect(files["a.txt"] == Data("hello\n".utf8) && files["empty"] == Data() && files["zeros"] == Data(count: 5_000))
        if name != "ustar" {
            #expect(files["klasör ğüş/şarkı.txt"] == Data("çğü\n".utf8) && files[long] == Data("deep\n".utf8))
            #expect(files["hard"] == files["a.txt"] && files.count == 6 && skipped == 1, "\(files.keys) \(skipped)")
        } else { #expect(files.count == 3 && skipped == 1) }
        #expect(!files.keys.contains { $0.contains("._") })
    }

    /// Many tiny packed files behind each other must not cost a new read each.
    @Test func manyPackedFilesInARowEndQuickly() throws {
        let fixture = try Fixture()
        let one = try Data(contentsOf: sample("nameless", .gz))
        let count = 60_000
        let all = (0..<count).reduce(into: Data()) { all, _ in all += one }
        var result = Data()
        let time = try ContinuousClock().measure { result = try open(write(all, fixture), .gz).files.values.first ?? Data() }
        #expect(result.count == 6 * count && time < .seconds(5), "\(result.count) \(time)")
    }

    @Test func packedFilesKeepTheirName() throws {
        #expect(try open(sample("named", .gz), .gz).files == ["named.txt": Data("hello\n".utf8)])
        #expect(try open(sample("nameless", .gz), .gz).files == [ArchiveManifest.unnamed: Data("hello\n".utf8)])
        // Two packed files behind each other are one, and zeros at the end do not matter.
        let fixture = try Fixture()
        let one = try Data(contentsOf: sample("nameless", .gz))
        #expect(try open(write(one + one + Data(count: 700), fixture), .gz).files.values.first == Data("hello\nhello\n".utf8))
    }

    @Test func everyPairKeepsEveryFile() async throws {
        let source = try sample("pax", .tar)
        let expected = try open(source, .tar).files
        for first in [FileFormat.zip, .gz] {
            let fixture = try Fixture()
            let packed = try await convert(source, .tar, first, fixture)
            #expect(packed.notices == [.linksDropped(1)])
            #expect(try open(packed.url, first).files == expected)
            for second in FormatCatalog.outputs(for: first) {
                let next = try Fixture()
                let result = try await convert(packed.url, first, second, next)
                #expect(result.notices.isEmpty)
                #expect(try open(result.url, second).files == expected, "\(first) \(second)")
                #expect(try FileManager.default.contentsOfDirectory(atPath: next.folder.path) == ["output-1.\(second.rawValue)"])
            }
        }
    }

    @Test(arguments: ["../evil", "a/../../evil", "/etc/evil", "a/..", "a:b"]) func namesThatLeaveTheFolderAreRefused(_ name: String) throws {
        let fixture = try Fixture()
        let data = TarFile.header(name, 1, modified: 0) + Data([1]) + TarFile.padding(1) + TarFile.ending
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try open(write(data, fixture), .tar) }
        // The name inside a GZ file is only used when it is harmless.
        let packed = Data([0x1F, 0x8B, 8, 8, 0, 0, 0, 0, 0, 3]) + Data(name.utf8) + Data([0]) + (try Data(contentsOf: sample("nameless", .gz))).dropFirst(10)
        #expect(try open(write(packed, fixture), .gz).files.keys.allSatisfy { !$0.contains("/") && !$0.contains("..") && !$0.contains(":") })
    }

    @Test func newerVersionsReplaceOlderOnes() throws {
        func file(_ name: String, _ text: String) -> Data { TarFile.header(name, Int64(text.utf8.count), modified: 0) + Data(text.utf8) + TarFile.padding(Int64(text.utf8.count)) }
        let fixture = try Fixture()
        let archive = try write(file("a", "old") + file("b", "x") + file("./a", "newer") + TarFile.ending, fixture)
        #expect(try open(archive, .tar).files == ["a": Data("newer".utf8), "b": Data("x".utf8)])
        // Two names that only differ in case would overwrite each other on most disks.
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try open(write(file("a", "1") + file("A", "2"), fixture), .tar) }
    }

    @Test func bombsAreStopped() async throws {
        let fixture = try Fixture(), next = try Fixture()
        let name = "zeros"
        let tar = TarFile.header(name, 30_000_000, modified: 0) + Data(count: 30_000_000) + TarFile.padding(30_000_000) + TarFile.ending
        // Our own packed result may be that small, but nobody else's.
        let bomb = try await convert(try write(tar, fixture), .tar, .gz, next).url
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try open(bomb, .gz) }
        var limits = Limits()
        limits.extractedBytes = 1_000
        #expect(throws: CodedError(.inputTooLarge)) { try open(sample("pax", .tar), .tar, limits: limits) }
        limits.extractedBytes = 3
        #expect(throws: CodedError(.inputTooLarge)) { try open(sample("named", .gz), .gz, limits: limits) }
        limits = Limits()
        limits.archiveEntries = 2
        #expect(throws: CodedError(.inputTooLarge)) { try open(sample("pax", .tar), .tar, limits: limits) }
    }

    @Test func damageIsNoticed() throws {
        let fixture = try Fixture()
        let packed = try Data(contentsOf: sample("named", .gz))
        for length in [12, packed.count - 9, packed.count - 1] {
            #expect(throws: CodedError(.inputDamaged)) { try open(write(packed.prefix(length), fixture), .gz) }
        }
        var wrong = packed
        wrong[packed.count - 6] ^= 1
        #expect(throws: CodedError(.inputDamaged)) { try open(write(wrong, fixture), .gz) }
        #expect(throws: CodedError(.inputTypeMismatch)) { try open(write(Data("no archive at all".utf8), fixture), .tar) }
        var random = SystemRandomNumberGenerator()
        for name in ["pax", "gnutar"] {
            let whole = try Data(contentsOf: sample(name, .tar))
            for _ in 0..<150 {
                var data = whole
                for _ in 0..<4 { data[Int.random(in: 0..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
                do { _ = try open(write(data, fixture), .tar) } catch { #expect(error is CodedError, "\(error)") }
            }
        }
    }

    @Test func largeNumbersAreUnderstood() throws {
        // More than eight gigabytes do not fit into the usual digits. The file is shorter, so the size is refused, not misread.
        let fixture = try Fixture()
        #expect(throws: CodedError(.inputDamaged)) { try open(write(TarFile.header("big", 9_000_000_000, modified: 0) + TarFile.ending, fixture), .tar) }
        #expect(TarFile.header("big", 9_000_000_000, modified: 0).range(of: Data("19 size=9000000000\n".utf8)) != nil)
    }
}
