import CoreImage
import CoreText
import FileSecurity
import Foundation
import ImageIO
import Observability
import PDFKit
import ServiceBridge
import Testing
import ToolPlan
@testable import Converters

/// Everything here goes through the same entry point as a request from the app.
private final class Bench {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    private var work: URL { folder.appending(path: "work") }

    init() throws { try FileManager.default.createDirectory(at: folder.appending(path: "work"), withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    func file(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }

    /// One page per text.
    func pdf(
        _ name: String, _ pages: [String], protection: [CFString: Any] = [:], info: [CFString: Any] = [:]
    ) throws -> URL {
        let url = folder.appending(path: name)
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, protection.merging(info) { $1 } as CFDictionary))
        for text in pages {
            context.beginPage(mediaBox: &box)
            context.textPosition = CGPoint(x: 20, y: 100)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text)), context)
            context.endPage()
        }
        context.closePDF()
        return url
    }

    func run(
        _ plan: ToolPlan, _ urls: [URL], _ format: FileFormat, to output: FileFormat? = nil, password: String? = nil,
        limits: Limits = Limits()
    ) async throws -> ServiceOutput {
        let handler = RequestHandler(storage: PrivateStorage(root: work), limits: limits)
        let request = ServiceRequest(
            action: .tool, declared: format, output: output ?? ToolCatalog.output(for: plan.tool, from: format),
            others: Array(repeating: format, count: urls.count - 1), plan: plan, password: password, trace: .root())
        let before = try urls.map { try Data(contentsOf: $0) }
        let result: Result<ServiceOutput, any Error>
        do { result = .success(try await handler.perform(request, try urls.map { try FileHandle(forReadingFrom: $0) }, EventLog(sinks: []))) } catch {
            result = .failure(error)
        }
        #expect(try urls.map { try Data(contentsOf: $0) } == before, "originals never change")
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty, "nothing stays behind")
        return try result.get()
    }

    /// Splits the answer into its files.
    func contents(_ output: ServiceOutput) throws -> [Data] {
        try output.handle.seek(toOffset: 0)
        let all = try output.handle.readToEnd() ?? Data()
        guard !output.parts.isEmpty else { return [all] }
        #expect(output.parts.reduce(0, +) == Int64(all.count))
        var start = 0
        return output.parts.map { size in
            defer { start += Int(size) }
            return all.subdata(in: start..<(start + Int(size)))
        }
    }

    func texts(_ output: ServiceOutput) throws -> [[String]] {
        try contents(output).map { data in
            let document = try #require(PDFDocument(data: data))
            return (0..<document.pageCount).map {
                (document.page(at: $0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    func report(_ output: ServiceOutput) throws -> ToolReport { try ToolReport(reading: try #require(contents(output).first)) }
}

@Suite struct PDFToolTests {
    @Test func mergeKeepsTheOrder() async throws {
        let bench = try Bench()
        let files = [try bench.pdf("a", ["one", "two"]), try bench.pdf("b", ["three"])]
        #expect(try bench.texts(try await bench.run(.merge, files, .pdf)) == [["one", "two", "three"]])
        #expect(try bench.texts(try await bench.run(.merge, files.reversed(), .pdf)) == [["three", "one", "two"]])
    }

    @Test func splitMakesOneFilePerPart() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one", "two", "three"])
        #expect(try bench.texts(try await bench.run(.split(.every(2)), [file], .pdf)) == [["one", "two"], ["three"]])
        #expect(try bench.texts(try await bench.run(.split(.ranges([3...3, 1...2])), [file], .pdf)) == [["three"], ["one", "two"]])
        await #expect(throws: CodedError(.pageOutOfRange)) { try await bench.run(.split(.ranges([2...4])), [file], .pdf) }
    }

    @Test func organizeReordersTurnsAndRemoves() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one", "REMOVED-PAGE", "three"])
        let plan = ToolPlan.organize([PagePlan(number: 3, quarterTurns: 1), PagePlan(number: 1), PagePlan(number: 1)])
        let output = try await bench.run(plan, [file], .pdf)
        #expect(try bench.texts(output) == [["three", "one", "one"]])
        let document = try #require(PDFDocument(data: try bench.contents(output)[0]))
        #expect(document.page(at: 0)?.rotation == 90 && document.page(at: 1)?.rotation == 0)
        #expect(document.findString("REMOVED", withOptions: []).isEmpty)
        // Streams are counted, because their text is compressed: no page of the source may hide in the file.
        let one = try bench.contents(try await bench.run(.organize([PagePlan(number: 1)]), [file], .pdf))[0]
        #expect(streams(one) < streams(try Data(contentsOf: file)))
        await #expect(throws: CodedError(.pageOutOfRange)) { try await bench.run(.organize([PagePlan(number: 4)]), [file], .pdf) }
    }

    private func streams(_ data: Data) -> Int { String(decoding: data, as: UTF8.self).components(separatedBy: "endstream").count }

    @Test func passwordsOpenProtectedFiles() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one", "two"], protection: [kCGPDFContextUserPassword: "u1", kCGPDFContextOwnerPassword: "o1"])
        await #expect(throws: CodedError(.pdfPasswordRequired)) { try await bench.run(.split(.every(1)), [file], .pdf) }
        await #expect(throws: CodedError(.pdfPasswordWrong)) { try await bench.run(.split(.every(1)), [file], .pdf, password: "x") }
        let output = try await bench.run(.split(.every(1)), [file], .pdf, password: "u1")
        #expect(try bench.texts(output) == [["one"], ["two"]] && output.notices.contains(.passwordRemoved))
    }

    @Test func restrictionsOfTheAuthorAreRespected() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one", "two"], protection: [
            kCGPDFContextOwnerPassword: "o1", kCGPDFContextAccessPermissions: 0])
        await #expect(throws: CodedError(.inputProtected)) { try await bench.run(.split(.every(1)), [file], .pdf) }
    }

    @Test func compressionShrinksPicturesOrRefuses() async throws {
        let bench = try Bench()
        let fixture = try Fixture()
        let url = bench.folder.appending(path: "scan")
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPage(mediaBox: &box)
        context.draw(try fixture.noise(width: 2_000, height: 1_300), in: box)
        context.endPage()
        context.closePDF()
        let output = try await bench.run(.compress(.quality(0.5)), [url], .pdf)
        #expect(try bench.contents(output)[0].count < Data(contentsOf: url).count / 2)
        await #expect(throws: CodedError(.compressionTargetUnreachable)) {
            try await bench.run(.compress(.targetBytes(1_000)), [url], .pdf)
        }
    }

    @Test func damagedFilesAreRefused() async throws {
        let bench = try Bench()
        let file = try bench.file("a", Data("%PDF-1.7\nnothing".utf8))
        await #expect(throws: CodedError(.inputDamaged)) { try await bench.run(.split(.every(1)), [file], .pdf) }
    }
}

@Suite struct MetadataToolTests {
    private func photo(_ bench: Bench, _ format: FileFormat) async throws -> URL {
        let url = bench.folder.appending(path: "photo")
        let picture = try Fixture().noise(width: 60, height: 40)
        let details: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 41.0, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 29.0, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "MARKER-ARTIST", kCGImagePropertyTIFFCopyright: "MARKER-RIGHTS"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "MARKER-COMMENT"],
        ]
        try await Image.write(to: url, as: format) { CGImageDestinationAddImage($0, picture, details as CFDictionary) }
        return url
    }

    @Test func showsWhatThePictureTells() async throws {
        let bench = try Bench()
        let report = try bench.report(try await bench.run(.readMetadata, [try await photo(bench, .jpg)], .jpg))
        #expect(report.hasLocation && report.fields[.author] == "MARKER-ARTIST" && report.fields[.title] == nil)
        #expect(report.entries.contains { $0.value == "MARKER-COMMENT" })
    }

    @Test(arguments: [FileFormat.jpg, .png, .heic, .tiff, .avif]) func clearingLeavesNothing(_ format: FileFormat) async throws {
        let bench = try Bench()
        let output = try await bench.run(.writeMetadata(MetadataChange(removesAll: true)), [try await photo(bench, format)], format)
        let data = try bench.contents(output)[0]
        for text in ["MARKER", "GPSLatitude"] { #expect(data.range(of: Data(text.utf8)) == nil) }
        let report = try bench.report(try await bench.run(.readMetadata, [bench.file("result", data)], format))
        #expect(!report.hasLocation && report.fields[.author] == nil && report.fields[.copyright] == nil)
    }

    @Test func locationGoesAndTheRestStays() async throws {
        let bench = try Bench()
        let output = try await bench.run(.writeMetadata(MetadataChange(removesLocation: true)), [try await photo(bench, .jpg)], .jpg)
        let report = try bench.report(try await bench.run(.readMetadata, [bench.file("result", bench.contents(output)[0])], .jpg))
        #expect(!report.hasLocation && report.fields[.author] == "MARKER-ARTIST")
    }

    @Test(arguments: [FileFormat.jpg, .png, .heic, .tiff, .avif]) func fieldsAreWritten(_ format: FileFormat) async throws {
        let bench = try Bench()
        let change = MetadataChange(values: [.title: "Göl", .author: "Ece", .description: "At the lake", .copyright: "", .keywords: "a, b"])
        let output = try await bench.run(.writeMetadata(change), [try await photo(bench, format)], format)
        let report = try bench.report(try await bench.run(.readMetadata, [bench.file("result", bench.contents(output)[0])], format))
        #expect(try bench.contents(output)[0].range(of: Data("MARKER-RIGHTS".utf8)) == nil, "a removed text must be gone everywhere")
        #expect(report.fields == [.title: "Göl", .author: "Ece", .description: "At the lake", .keywords: "a, b"])
    }

    @Test func documentsWorkToo() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one"], info: [kCGPDFContextTitle: "MARKER-TITLE", kCGPDFContextAuthor: "MARKER-AUTHOR"])
        #expect(try bench.report(try await bench.run(.readMetadata, [file], .pdf)).fields[.title] == "MARKER-TITLE")
        let changed = try await bench.run(.writeMetadata(MetadataChange(values: [.title: "Yeni", .keywords: "x, y"])), [file], .pdf)
        let report = try bench.report(try await bench.run(.readMetadata, [bench.file("b", bench.contents(changed)[0])], .pdf))
        #expect(report.fields == [.title: "Yeni", .author: "MARKER-AUTHOR", .keywords: "x, y"])
        let cleared = try bench.contents(try await bench.run(.writeMetadata(MetadataChange(removesAll: true)), [file], .pdf))[0]
        let attributes = try #require(PDFDocument(data: cleared)).documentAttributes ?? [:]
        #expect(!attributes.values.contains { String(describing: $0).contains("MARKER") })
        await #expect(throws: CodedError(.metadataUnsupported)) {
            try await bench.run(.writeMetadata(MetadataChange(values: [.copyright: "x"])), [file], .pdf)
        }
    }
}

@Suite struct CodeToolTests {
    @Test func contentIsReturnedAsText() async throws {
        let bench = try Bench()
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data("https://example.com/?a=1".utf8), forKey: "inputMessage")
        let code = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let page = code.transformed(by: CGAffineTransform(translationX: 40, y: 40))
            .composited(over: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: code.extent.width + 80, height: code.extent.height + 80)))
        let image = try #require(CIContext().createCGImage(page, from: page.extent))
        let url = bench.folder.appending(path: "code")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        #expect(try bench.report(try await bench.run(.readQR, [url], .png)).entries.map(\.value) == ["https://example.com/?a=1"])
    }

    @Test func picturesWithoutACodeSaySo() async throws {
        let bench = try Bench()
        let fixture = try Fixture()
        try fixture.makePNG(alpha: false)
        let file = try bench.file("a", Data(contentsOf: fixture.input))
        await #expect(throws: CodedError(.qrNotFound)) { try await bench.run(.readQR, [file], .png) }
    }
}

@Suite struct ArchiveToolTests {
    private func zip(_ files: [(String, Data)]) throws -> Data {
        var zip = ZipWriter()
        for (name, data) in files { try zip.add(name, data) }
        return zip.finish()
    }

    private func text(_ names: String...) throws -> Data { try zip(names.map { ($0, Data("x".utf8)) }) }

    @Test func filesArriveInOrderWithoutSystemFiles() async throws {
        let bench = try Bench()
        let large = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 7) })
        let archive = try bench.file("a", zip([
            ("folder/", Data()), ("folder/çay.txt", Data("tea".utf8)), ("large.bin", large), ("empty", Data()),
            ("__MACOSX/._x", Data("m".utf8)), ("folder/.DS_Store", Data("d".utf8))]))
        let output = try await bench.run(.extractArchive, [archive], .zip)
        let parts = try bench.contents(output)
        let manifest = try JSONDecoder().decode(ArchiveManifest.self, from: parts[0])
        #expect(manifest.files.map(\.path) == ["folder/çay.txt", "large.bin", "empty"])
        #expect(manifest.files.map(\.byteCount) == [3, 3_000_000, 0] && parts[1] == Data("tea".utf8) + large)
    }

    @Test(arguments: ["../evil", "/etc/evil", "a/../../b", "a\\b", "C:evil", "a//b", "./a", "a/./b", "a\u{202E}txt.exe"])
    func namesThatLeaveTheFolderAreRefused(_ name: String) async throws {
        let bench = try Bench()
        let archive = try bench.file("a", text("good", name))
        await #expect(throws: CodedError(.inputArchiveUnsafe)) { try await bench.run(.extractArchive, [archive], .zip) }
    }

    @Test func namesThatMeetOnDiskAreRefused() async throws {
        let bench = try Bench()
        for names in [["Readme", "README"], ["a", "A/b"], ["\u{E9}", "e\u{301}"]] {
            let archive = try bench.file("a", zip(names.map { ($0, Data("x".utf8)) }))
            await #expect(throws: CodedError(.inputArchiveUnsafe)) { try await bench.run(.extractArchive, [archive], .zip) }
        }
    }

    @Test func linksAreRefused() async throws {
        let bench = try Bench()
        var data = try text("link", "link2")
        let start = try #require(data.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
        data.replaceSubrange((start + 40)..<(start + 42), with: [0xFF, 0xA1])
        let archive = try bench.file("a", data)
        await #expect(throws: CodedError(.inputArchiveUnsafe)) { try await bench.run(.extractArchive, [archive], .zip) }
    }

    @Test func bombsAreRefused() async throws {
        let bench = try Bench()
        let bomb = try bench.file("a", zip([("zeros", Data(count: 30_000_000))]))
        await #expect(throws: CodedError(.inputArchiveUnsafe)) { try await bench.run(.extractArchive, [bomb], .zip) }
        var limits = Limits()
        limits.extractedBytes = 1_000
        let large = try bench.file("b", zip([("a", Data(count: 600)), ("b", Data(count: 600))]))
        await #expect(throws: CodedError(.inputTooLarge)) { try await bench.run(.extractArchive, [large], .zip, limits: limits) }
        // The directory promises less than the data holds.
        var lying = try zip([("a", Data(count: 600))])
        let start = try #require(lying.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
        lying.replaceSubrange((start + 24)..<(start + 28), with: [5, 0, 0, 0])
        let small = try bench.file("c", lying)
        await #expect(throws: CodedError(.inputArchiveUnsafe)) { try await bench.run(.extractArchive, [small], .zip) }
    }

    @Test func emptyAndDamagedArchivesAreRefused() async throws {
        let bench = try Bench()
        let empty = try bench.file("a", zip([]))
        await #expect(throws: CodedError(.inputEmpty)) { try await bench.run(.extractArchive, [empty], .zip) }
        var data = try zip([("a", Data((0..<2_000).map { UInt8(truncatingIfNeeded: $0 &* 73) }))])
        data[40] ^= 0xFF
        let damaged = try bench.file("b", data)
        await #expect(throws: CodedError(.inputDamaged)) { try await bench.run(.extractArchive, [damaged], .zip) }
    }
}

@Suite struct PageTests {
    @Test func everyPageBecomesASmallPicture() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one", "two", "three"], protection: [kCGPDFContextUserPassword: "u1", kCGPDFContextOwnerPassword: "o1"])
        let handler = RequestHandler(storage: PrivateStorage(root: bench.folder.appending(path: "work")))
        func pages(_ password: String?) async throws -> [RawPicture] {
            let request = ServiceRequest(action: .pages, declared: .pdf, output: .pdf, password: password, trace: .root())
            let output = try await handler.perform(request, [try FileHandle(forReadingFrom: file)], EventLog(sinks: []))
            return try RawPicture.list(reading: output.handle, parts: output.parts, maximumSide: 200)
        }
        let pictures = try await pages("u1")
        #expect(pictures.count == 3 && pictures.allSatisfy { $0.width > $0.height && $0.width <= 180 })
        await #expect(throws: CodedError(.pdfPasswordRequired)) { try await pages(nil) }
        let request = ServiceRequest(action: .pages, declared: .png, output: .png, trace: .root())
        await #expect(throws: CodedError(.previewUnavailable)) {
            try await handler.perform(request, [try FileHandle(forReadingFrom: file)], EventLog(sinks: []))
        }
    }

    @Test func protectedFilesConvertWithTheirPassword() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["Hello page"], protection: [kCGPDFContextUserPassword: "u1", kCGPDFContextOwnerPassword: "o1"])
        let handler = RequestHandler(storage: PrivateStorage(root: bench.folder.appending(path: "work")))
        let request = ServiceRequest(action: .convert, declared: .pdf, output: .txt, password: "u1", trace: .root())
        let output = try await handler.perform(request, [try FileHandle(forReadingFrom: file)], EventLog(sinks: []))
        #expect(String(decoding: try bench.contents(output)[0], as: UTF8.self).contains("Hello page"))
    }
}

@Suite struct ToolRequestTests {
    @Test func toolsOnlyAcceptTheirFiles() async throws {
        let bench = try Bench()
        let file = try bench.pdf("a", ["one"])
        await #expect(throws: CodedError(.conversionUnsupported)) { try await bench.run(.crop(.full), [file], .pdf) }
        await #expect(throws: CodedError(.conversionUnsupported)) { try await bench.run(.merge, [file], .pdf) }
        await #expect(throws: CodedError(.conversionUnsupported)) { try await bench.run(.split(.every(1)), [file], .pdf, to: .png) }
        await #expect(throws: CodedError(.inputTypeMismatch)) { try await bench.run(.crop(.full), [file], .png) }
    }

    @Test func theWheelOffersWhatFits() {
        #expect(ToolCatalog.tools(for: [.pdf]) == [.compress, .metadata, .split, .organize])
        #expect(ToolCatalog.tools(for: [.pdf, .pdf]) == [.compress, .merge])
        #expect(ToolCatalog.tools(for: [.zip]) == [.extractArchive])
        #expect(ToolCatalog.tools(for: [.png, .jpg]) == [.compress, .edit, .frame, .collage, .imagesToPDF])
        #expect(ToolCatalog.tools(for: [.png, .pdf]) == [.compress])
        #expect(ToolCatalog.tools(for: [.mov]) == [.compress, .metadata, .crop, .redact, .split, .trim, .speed, .snapshot, .mute])
        #expect(ToolCatalog.tools(for: [.mov, .mp4]) == [.compress, .speed, .join, .mute])
        #expect(ToolCatalog.tools(for: [.m4a]) == [.compress, .metadata, .redact, .trim, .normalize, .channels, .audioToVideo])
        #expect(ToolCatalog.tools(for: [nil]).isEmpty && ToolCatalog.tools(for: []).isEmpty)
    }
}
