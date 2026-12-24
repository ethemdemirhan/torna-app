import FileSecurity
import Foundation
import Observability
import ServiceBridge
import Testing
import ToolPlan
@testable import Converters

/// Valid files of every format are damaged at random and go through the same door as files of the user.
/// The only allowed answers are a result or an error with a code, in reasonable time.
/// `DAMAGE_SECONDS` makes the search longer and `DAMAGE_FORMAT` limits it to one format.
@Suite struct DamagedFileTests {
    private static let environment = ProcessInfo.processInfo.environment
    private static let seconds = environment["DAMAGE_SECONDS"].flatMap(Double.init) ?? 0.3
    private static let formats = environment["DAMAGE_FORMAT"].flatMap(FileFormat.init(rawValue:)).map { [$0] } ?? FileFormat.allCases
    /// Even a large damaged number may not keep the service busy for long.
    private static let slowest = Duration.seconds(20)

    @Test(arguments: formats) func damagedFilesEndWithACode(_ format: FileFormat) async throws {
        let fixture = try Fixture()
        let work = fixture.folder.appending(path: "work")
        let source = try await Self.valid(format, fixture)
        var limits = Limits()
        limits.extractedBytes = 200_000_000
        // The undamaged file gets the time it has in the app. On a busy Mac one frame can take longer than two seconds.
        let usual = RequestHandler(storage: PrivateStorage(root: work), limits: limits)
        limits.frameSeconds = 2
        let short = RequestHandler(storage: PrivateStorage(root: work), limits: limits)
        var random = SystemRandomNumberGenerator()
        let end = ContinuousClock.now + .seconds(Self.seconds)
        var (rounds, results) = (0, 0)
        let place = fixture.folder.appending(path: "damaged")
        // The undamaged file comes first and has to work.
        while rounds < 2 || .now < end {
            let data = rounds == 0 ? source : try Self.damage(source, format, &random)
            // Stays behind when the process ends, so the case can be looked at.
            try data.write(to: place)
            let handler = rounds == 0 ? usual : short
            let start = ContinuousClock.now
            for request in Self.requests(format, rounds, &random) {
                do {
                    let output = try await handler.perform(request, [try FileHandle(forReadingFrom: place)], EventLog(sinks: []))
                    results += 1
                    #expect(try FileAccess.regularFileSize(output.handle) >= 0)
                } catch {
                    guard error is CodedError else {
                        Issue.record("\(format) \(request.output): \(error) \(Self.keep(data, format))")
                        continue
                    }
                    if rounds == 0, request.action == .convert { Issue.record("The undamaged file failed: \(format) to \(request.output) \(error)") }
                }
            }
            let duration = start.duration(to: .now)
            #expect(duration < Self.slowest, "\(format) took \(duration), \(Self.keep(data, format))")
            rounds += 1
        }
        #expect(results > 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty, "nothing stays behind")
        #expect(Self.seconds <= 1 || rounds > 10, "\(format): \(rounds) files, \(results) results")
    }

    /// Kept only in a long search, for a look at the cause.
    private static func keep(_ data: Data, _ format: FileFormat) -> String {
        guard seconds > 1 else { return "" }
        let url = FileManager.default.temporaryDirectory.appending(path: "damage-\(UUID().uuidString).\(format.rawValue)")
        do { try data.write(to: url) } catch { return "not kept" }
        return url.path
    }

    private static func requests(_ format: FileFormat, _ round: Int, _ random: inout some RandomNumberGenerator) -> [ServiceRequest] {
        let outputs = FormatCatalog.outputs(for: format)
        var result = [ServiceRequest(action: .preview, declared: format, output: format, trace: .root())]
        if let output = outputs.randomElement(using: &random) { result.append(ServiceRequest(action: .convert, declared: format, output: output, trace: .root())) }
        let plan: ToolPlan? = switch format {
        case .zip, .tar, .gz: .extractArchive
        case .jpg, .png, .heic, .tiff, .pdf: .readMetadata
        case .mov, .mp4, .wav, .m4a, .aiff: .inspectMedia(.trim)
        default: nil
        }
        if let plan { result.append(ServiceRequest(action: .tool, declared: format, output: ToolCatalog.output(for: plan.tool, from: format), plan: plan, trace: .root())) }
        return result
    }

    // MARK: Damage

    private static func damage(_ data: Data, _ format: FileFormat, _ random: inout some RandomNumberGenerator) throws -> Data {
        // The checksums of a ZIP file would hide most damage, so its parts are damaged and packed again.
        guard data.starts(with: Data("PK".utf8)), Int.random(in: 0..<4, using: &random) > 0 else { return change(data, &random) }
        let url = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
        try data.write(to: url)
        defer { do { try FileManager.default.removeItem(at: url) } catch { Issue.record("cleanup failed") } }
        let archive = try ZipArchive(FileHandle(forReadingFrom: url), limits: Limits())
        let victim = archive.names.randomElement(using: &random)
        var zip = ZipWriter()
        for name in archive.names {
            let part = try archive.read(name) ?? Data()
            try zip.add(name, name == victim ? change(part, &random) : part)
        }
        return zip.finish()
    }

    private static func change(_ data: Data, _ random: inout some RandomNumberGenerator) -> Data {
        var bytes = [UInt8](data)
        for _ in 0..<Int.random(in: 1...8, using: &random) {
            guard bytes.count > 8 else { return Data(bytes) }
            // Headers are at the start, where damage matters most.
            let range = Bool.random(using: &random) ? bytes.count : min(bytes.count, 512)
            let place = Int.random(in: 0..<range, using: &random)
            switch Int.random(in: 0..<7, using: &random) {
            case 0: bytes[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
            case 1: bytes[place] = [0, 1, 0x7F, 0x80, 0xFF].randomElement(using: &random) ?? 0
            case 2:
                let value: [UInt8] = [[0xFF, 0xFF, 0xFF, 0xFF], [0x7F, 0xFF, 0xFF, 0xFF], [0, 0, 0, 0x80], [0, 0, 0, 0]].randomElement(using: &random) ?? []
                for (index, byte) in value.enumerated() where place + index < bytes.count { bytes[place + index] = byte }
            case 3: bytes.removeSubrange(place..<min(bytes.count, place + Int.random(in: 1...64, using: &random)))
            case 4: bytes.insert(contentsOf: bytes[place..<min(bytes.count, place + Int.random(in: 1...400, using: &random))], at: place)
            case 5: bytes.insert(contentsOf: Array("99999999999999999999".utf8), at: place)
            default: if Int.random(in: 0..<4, using: &random) == 0 { bytes.removeLast(bytes.count - max(8, place)) }
            }
        }
        return Data(bytes)
    }

    // MARK: Valid files

    private static let note = "# Title\n\nSome *text* with a [link](https://example.com).\n\n- one\n  - two\n\n| a | b |\n|---|---|\n| 1 | 2 |\n"

    private static func valid(_ format: FileFormat, _ fixture: Fixture) async throws -> Data {
        func sample(_ name: String, _ kind: String) throws -> Data {
            try Data(contentsOf: try #require(Bundle.module.url(forResource: name, withExtension: kind, subdirectory: "Samples")))
        }
        func made(_ data: Data, _ from: FileFormat) async throws -> Data {
            let place = fixture.folder.appending(path: "seed-\(UUID().uuidString)")
            try data.write(to: place)
            let handler = RequestHandler(storage: PrivateStorage(root: fixture.folder.appending(path: "seeds")))
            let request = ServiceRequest(action: .convert, declared: from, output: format, trace: .root())
            return try await handler.perform(request, [try FileHandle(forReadingFrom: place)], EventLog(sinks: [])).handle.readToEnd() ?? Data()
        }
        func png() async throws -> Data {
            try await fixture.make(.png, images: [try fixture.noise(width: 48, height: 32)])
            return try Data(contentsOf: fixture.input)
        }
        let sound = joined(
            Data("RIFF".utf8), little(36 + 32_000, 4), Data("WAVEfmt ".utf8), little(16, 4), little(1, 2), little(1, 2), little(16_000, 4),
            little(32_000, 4), little(2, 2), little(16, 2), Data("data".utf8), little(32_000, 4),
            (0..<16_000).reduce(into: Data()) { $0 += little(Int(9_000 * sin(Double($1) / 6)) & 0xFFFF, 2) })
        switch format {
        case .png: return try await png()
        case .jpg, .heic, .tiff, .bmp, .webp, .avif: return try await made(try await png(), .png)
        case .gif: return try await made(try sample("avc", "mkv"), .mkv)
        case .svg: return Data("""
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 20"><defs><linearGradient id="g"><stop offset="0" stop-color="red"/>\
            </linearGradient></defs><g transform="scale(1.5)"><path d="M1 1 L9 9 C1 2 3 4 5 6 Z" fill="url(#g)"/><circle cx="9" cy="9" r="5"/>\
            <text x="2" y="9" font-size="4">text</text></g></svg>
            """.utf8)
        case .md, .txt: return Data(note.utf8)
        case .pdf, .docx, .rtf, .html, .epub: return try await made(Data(note.utf8), .md)
        case .rtfd: return Data("{\\rtf1\\ansi\\ansicpg1254 {\\fonttbl\\f0 Helvetica;}\\f0\\b Title\\b0\\par text \\u350? {\\*\\unknown x}\\par}".utf8)
        case .pptx:
            let page = fixture.folder.appending(path: "page.pdf")
            _ = try await fixture.convert(note, .md, .pdf)
            try FileManager.default.copyItem(at: fixture.folder.appending(path: "output-1.pdf"), to: page)
            return try await made(try Data(contentsOf: page), .pdf)
        case .ppt: return oldPresentation()
        case .pages:
            var zip = ZipWriter()
            try zip.add("Index/Document.iwa", Data([1]))
            try await fixture.make(.jpg, images: [try fixture.noise(width: 48, height: 32)])
            try zip.add("preview.jpg", try Data(contentsOf: fixture.input))
            return zip.finish()
        case .csv, .tsv: return Data("name;value\n\"a;b\";12,5\nx;2026-12-23\n".replacing(";", with: format == .tsv ? "\t" : ";").utf8)
        case .xlsx, .ods: return try await made(Data("name;value\nlake;12.5\n;=1+1\n".utf8), .csv)
        case .xls: return xls()
        case .srt: return Data("1\n00:00:01,000 --> 00:00:02,000\n<i>Hello</i>\n\n2\n00:00:03,000 --> 00:00:04,000\nyou\n".utf8)
        case .vtt: return Data("WEBVTT\n\nNOTE x\n\n00:01.000 --> 00:02.000 align:start\n<v Bob>Hello\n".utf8)
        case .wav: return sound
        case .m4a, .aiff, .mp3, .flac, .ogg, .opus: return try await made(sound, .wav)
        case .mkv: return try sample("avc", "mkv")
        case .webm: return try sample("vp9", "webm")
        case .mov, .mp4: return try await made(try sample("avc", "mkv"), .mkv)
        case .avi:
            let movies = try MovieTests()
            return try Data(contentsOf: try movies.avi())
        case .zip: return try await made(try sample("pax", "tar"), .tar)
        case .tar: return try sample("pax", "tar")
        case .gz: return try sample("named", "gz")
        }
    }
}
