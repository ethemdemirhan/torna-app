import AppKit
import CoreGraphics
import FileSecurity
import Foundation
import Observability
import PDFKit
import Testing
@testable import Converters

private let sample = Document(blocks: [
    .heading(level: 1, [Span(text: "Çalışma İlkeleri")]),
    .paragraph([Span(text: "Plain "), Span(text: "bold", isBold: true), Span(text: " and "), Span(text: "italic", isItalic: true),
                Span(text: " with a "), Span(text: "link", link: "https://example.com/a?b=1&c=2"), Span(text: ".")]),
    .listItem(level: 0, number: nil, [Span(text: "first")]),
    .listItem(level: 1, number: nil, [Span(text: "inner")]),
    .heading(level: 2, [Span(text: "Steps")]),
    .listItem(level: 0, number: 1, [Span(text: "one")]),
    .listItem(level: 0, number: 2, [Span(text: "two")]),
    .paragraph([Span(text: "between")]),
    .listItem(level: 0, number: 5, [Span(text: "five")]),
    .table([[[Span(text: "Name")], [Span(text: "Value")]], [[Span(text: "x | y")], [Span(text: "2 < 3")]]]),
])

private func docx(_ parts: [String: String] = [:], body: String = "<w:p><w:r><w:t>text</w:t></w:r></w:p>") throws -> Data {
    var zip = ZipWriter()
    let space = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"r\" xmlns:mc=\"mc\""
    let all = ["[Content_Types].xml": "<Types/>", "word/document.xml": "<w:document \(space)><w:body>\(body)</w:body></w:document>"]
        .merging(parts) { $1 }
    for (name, text) in all.sorted(by: { $0.key < $1.key }) { try zip.add(name, text) }
    return zip.finish()
}

extension Fixture {
    func read(docx data: Data, limits: Limits = Limits()) throws -> Document {
        try data.write(to: input)
        try TypeValidation.validate(FileHandle(forReadingFrom: input), declared: .docx, limits: limits)
        return try DocxReader.read(input, limits: limits)
    }

    func convert(_ text: String, _ from: FileFormat, _ to: FileFormat) async throws -> (url: URL, notices: [ConversionNotice]) {
        try Data(text.utf8).write(to: input)
        let job = job(to, from: from)
        let conversion = try await DocumentConverter().convert(job)
        try await DocumentConverter().verify(conversion, for: job)
        return (conversion.outputs[0], conversion.notices)
    }
}

@Suite struct DocxTests {
    @Test func writtenFileReadsBackUnchanged() throws {
        let fixture = try Fixture()
        let result = try fixture.read(docx: DocxWriter.write(sample))
        #expect(result.blocks == sample.blocks)
        #expect(result.notices.isEmpty)
    }

    /// Apple's own reader is a second, independent opinion.
    @Test func systemReaderUnderstandsTheFile() throws {
        let text = try NSAttributedString(data: DocxWriter.write(sample), options: [
            .documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
        for part in ["Çalışma İlkeleri", "bold", "inner", "x | y", "2 < 3"] { #expect(text.string.contains(part)) }
        let bold = (text.string as NSString).range(of: "bold").location
        let font = try #require(text.attribute(.font, at: bold, effectiveRange: nil) as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        // The system reader ignores links in every DOCX file, so the target is checked in the package itself.
        let fixture = try Fixture()
        try DocxWriter.write(sample).write(to: fixture.input)
        let links = try ZipArchive(FileHandle(forReadingFrom: fixture.input), limits: Limits()).read("word/_rels/document.xml.rels")
        #expect(String(decoding: try #require(links), as: UTF8.self)
            .contains("Target=\"https://example.com/a?b=1&amp;c=2\" TargetMode=\"External\""))
    }

    @Test func readsFilesFromTheSystemWriter() throws {
        let fixture = try Fixture()
        let source = NSMutableAttributedString(string: "Hello ", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        source.append(NSAttributedString(string: "strong", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
        let data = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [
            .documentType: NSAttributedString.DocumentType.officeOpenXML])
        let blocks = try fixture.read(docx: data).blocks
        #expect(blocks.first == .paragraph([Span(text: "Hello "), Span(text: "strong", isBold: true)]))
    }

    @Test func losesAreReportedAndHiddenTextStaysOut() throws {
        let fixture = try Fixture()
        let picture = "<w:r><w:drawing><a><blip/></a></w:drawing></w:r>"
        let document = try fixture.read(docx: docx(body: """
            <w:p>\(picture)<w:r><w:t>seen</w:t></w:r><w:r><w:rPr><w:vanish/></w:rPr><w:t>hidden</w:t></w:r>\
            <w:del><w:r><w:delText>deleted</w:delText></w:r></w:del></w:p>\
            <w:p><w:r><mc:AlternateContent><mc:Choice><w:drawing><blip/></w:drawing></mc:Choice>\
            <mc:Fallback><w:pict><imagedata/></w:pict></mc:Fallback></mc:AlternateContent></w:r></w:p>
            """))
        #expect(document.blocks == [.paragraph([Span(text: "seen")])])
        #expect(document.notices == [.imagesDropped(2), .contentDropped])
    }

    @Test func dangerousLinksBecomeText() throws {
        let fixture = try Fixture()
        for target in ["javascript:alert(1)", "file:///etc/passwd", "JAVASCRIPT:x", "//host/x"] {
            let document = try fixture.read(docx: docx(
                ["word/_rels/document.xml.rels": "<R><Relationship Id=\"a\" Type=\"x/hyperlink\" Target=\"\(target)\"/></R>"],
                body: "<w:p><w:hyperlink r:id=\"a\"><w:r><w:t>go</w:t></w:r></w:hyperlink></w:p>"))
            #expect(document.blocks == [.paragraph([Span(text: "go")])])
        }
    }

    @Test func circularStylesEnd() throws {
        let fixture = try Fixture()
        let document = try fixture.read(docx: docx(
            ["word/styles.xml": "<s xmlns:w=\"w\"><w:style w:styleId=\"A\"><w:basedOn w:val=\"B\"/></w:style><w:style w:styleId=\"B\"><w:basedOn w:val=\"A\"/></w:style></s>"],
            body: "<w:p><w:pPr><w:pStyle w:val=\"A\"/></w:pPr><w:r><w:t>x</w:t></w:r></w:p>"))
        #expect(document.blocks == [.paragraph([Span(text: "x")])])
    }
}

@Suite struct HostileArchiveTests {
    private func expect(_ code: ErrorCode, _ data: Data, limits: Limits = Limits()) throws {
        let fixture = try Fixture()
        #expect(throws: CodedError(code)) { try fixture.read(docx: data, limits: limits) }
    }

    /// Position of the first directory entry.
    private func directory(_ data: Data) throws -> Int {
        try #require(data.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
    }

    @Test(arguments: ["../../evil.xml", "/etc/evil", "a/../../b", "a\\..\\b", "C:evil"])
    func pathTraversalIsRefused(name: String) throws { try expect(.inputArchiveUnsafe, docx([name: "x"])) }

    @Test func symbolicLinkIsRefused() throws {
        var data = try docx()
        let start = try directory(data)
        data.replaceSubrange((start + 40)..<(start + 42), with: [0xFF, 0xA1])
        try expect(.inputArchiveUnsafe, data)
    }

    @Test func zipBombIsRefused() throws {
        var zip = ZipWriter()
        try zip.add("[Content_Types].xml", "<Types/>")
        try zip.add("word/document.xml", Data(count: 30_000_000))
        try expect(.inputArchiveUnsafe, zip.finish())
        var limits = Limits()
        limits.archiveBytes = 1_000
        try expect(.inputTooLarge, docx(["big": String(repeating: "x", count: 2_000)]), limits: limits)
        limits = Limits()
        limits.archiveEntries = 1
        try expect(.inputTooLarge, docx(), limits: limits)
    }

    /// The directory promises 5 bytes for the document, the data holds more.
    @Test func wrongSizeInTheDirectoryIsRefused() throws {
        var data = try docx()
        let name = try #require(data.range(of: Data("word/document.xml".utf8), options: .backwards)).lowerBound
        data.replaceSubrange((name - 22)..<(name - 18), with: [5, 0, 0, 0])
        try expect(.inputArchiveUnsafe, data)
    }

    @Test func encryptedAndBrokenArchivesAreRefused() throws {
        var data = try docx()
        let start = try directory(data)
        try expect(.inputDamaged, data.prefix(data.count - 30))
        data[start + 8] |= 1
        try expect(.inputProtected, data)
        try expect(.inputTypeMismatch, Data("plain text".utf8))
        var other = ZipWriter()
        try other.add("readme.txt", "just a zip")
        try expect(.inputTypeMismatch, other.finish())
    }

    @Test(arguments: [
        "<!DOCTYPE x [<!ENTITY e SYSTEM \"file:///etc/passwd\">]><w:document xmlns:w=\"w\"><w:body>&e;</w:body></w:document>",
        "<!DOCTYPE x [<!ENTITY a \"aaaa\"><!ENTITY b \"&a;&a;\">]><x>&b;</x>",
        "<?xml version=\"1.0\" encoding=\"UTF-7\"?><x/>",
    ]) func externalEntitiesAreRefused(xml: String) throws {
        try expect(.inputArchiveUnsafe, docx(["word/document.xml": xml]))
    }

    @Test func otherEncodingsCannotHideADeclaration() throws {
        let hidden = try #require("<!DOCTYPE x><x/>".data(using: .utf16))
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try XMLTree.parse(hidden) }
    }

    @Test func endlessNestingIsRefused() throws {
        let deep = String(repeating: "<a>", count: 5_000) + String(repeating: "</a>", count: 5_000)
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try XMLTree.parse(Data(deep.utf8)) }
    }
}

@Suite struct MarkdownTests {
    @Test func writtenTextReadsBackUnchanged() throws {
        #expect(try Markdown.read(Markdown.write(sample)).blocks == sample.blocks)
    }

    @Test(arguments: [
        "# not a heading", "1. not a list", "- no", "+ no", "* star * _under_ `code`", "[a](javascript:x)", "<script>x</script>",
        "a & b &amp; c", "back\\slash", "~~x~~ | y", "===", "---", "> quote", "![i](x)", "first\n# second\n    third", "$x$",
    ]) func specialCharactersSurvive(text: String) throws {
        let written = Markdown.write(PlainText.read(text))
        let back = try Markdown.read(written)
        #expect(back.blocks.count == 1 && back.notices.isEmpty, "\(written)")
        let expected = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        #expect(back.blocks.first == .paragraph([Span(text: expected)]), "\(written)")
    }

    @Test func activeContentIsDropped() throws {
        let document = try Markdown.read("""
            a <b onclick="x">b</b> [bad](javascript:alert) [good](https://a.b) ![pic](http://x/y.png)

            <script>alert(1)</script>
            """)
        let text = Markdown.write(document)
        #expect(!text.contains("<b") && !text.contains("script") && !text.contains("y.png"))
        #expect(text.contains("[good](<https://a.b>)") && text.contains("bad"))
        #expect(document.notices == [.contentDropped, .imagesDropped(1)])
    }

    @Test func emptyCellsKeepTheirPlace() throws {
        let document = try Markdown.read("|a|b|c|\n|-|-|-|\n|1||3|\n")
        #expect(document.blocks == [.table([[[Span(text: "a")], [Span(text: "b")], [Span(text: "c")]],
                                            [[Span(text: "1")], [], [Span(text: "3")]]])])
    }
}

@Suite struct DocumentConverterTests {
    @Test func plainTextFormatsWork() async throws {
        let fixture = try Fixture()
        let markdown = Markdown.write(sample)
        let text = try PlainText.load(try await fixture.convert(markdown, .md, .txt).url)
        #expect(text.contains("Çalışma İlkeleri\n\nPlain bold and italic with a link.\n\n• first\n    • inner"))
        #expect(text.contains("1. one\n2. two") && text.contains("Name\tValue\nx | y\t2 < 3"))
        for output in [FileFormat.pdf, .docx, .txt] {
            #expect(try await fixture.convert(markdown, .md, output).notices.isEmpty)
        }
        for output in [FileFormat.pdf, .docx, .md] {
            #expect(try await fixture.convert("line one\n  line two\n\n# x", .txt, output).notices.isEmpty)
        }
    }

    @Test func longTextFillsManyPagesWithoutLoss() async throws {
        let fixture = try Fixture()
        let words = (1...6_000).map { "word\($0)" }
        let url = try await fixture.convert(words.joined(separator: " "), .txt, .pdf).url
        let document = try #require(PDFDocument(url: url))
        #expect(document.pageCount > 5)
        let found = Set((document.string ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        #expect(words.allSatisfy(found.contains))
    }

    @Test func pdfHasClickableLinks() async throws {
        let fixture = try Fixture()
        let url = try await fixture.convert(Markdown.write(sample), .md, .pdf).url
        let links = PDFDocument(url: url)?.page(at: 0)?.annotations.compactMap { ($0.action as? PDFActionURL)?.url?.absoluteString }
        #expect(links == ["https://example.com/a?b=1&c=2"])
    }

    @Test func structureIsRecoveredFromAPDF() async throws {
        let fixture = try Fixture()
        let rows = (1...4).map { [[Span(text: "Item \($0)")], [Span(text: "\($0 * 10)")]] }
        let long = "This sentence is long enough to need more than one line on the page, because it goes on and on and on until the end of it."
        let source = Document(blocks: [
            .heading(level: 1, [Span(text: "Report")]), .paragraph([Span(text: long)]),
            .listItem(level: 0, number: nil, [Span(text: "alpha")]), .listItem(level: 0, number: nil, [Span(text: "beta")]),
            .listItem(level: 0, number: 1, [Span(text: "gamma")]), .table(rows), .paragraph([Span(text: "The end")]),
        ])
        try PDFWriter.write(source, to: fixture.input) { _ in }
        let job = fixture.job(.md, from: .pdf)
        let conversion = try await DocumentConverter().convert(job)
        #expect(conversion.notices == [.layoutSimplified])
        let blocks = try PDFTextReader.read(job).blocks
        #expect(blocks == source.blocks, "\(blocks)")
        for output in [FileFormat.docx, .txt] {
            let job = fixture.job(output, from: .pdf)
            try await DocumentConverter().verify(try await DocumentConverter().convert(job), for: job)
        }
    }

    @Test func scannedPagesAreRecognised() async throws {
        let fixture = try Fixture()
        try PDFWriter.write(Document(blocks: [.heading(level: 1, [Span(text: "Invoice number 4711")])]), to: fixture.input) { _ in }
        let page = try #require(PDFDocument(url: fixture.input)?.page(at: 0))
        let picture = try PDFSource.render(page, dotsPerInch: 200, maximumPixels: 10_000_000)
        try await fixture.make(.png, images: [picture])
        _ = try await ImageConverter().convert(fixture.job(.pdf))
        try FileManager.default.removeItem(at: fixture.input)
        try FileManager.default.moveItem(at: fixture.job(.pdf).outputURL(), to: fixture.input)
        let conversion = try await DocumentConverter().convert(fixture.job(.txt, from: .pdf))
        #expect(conversion.notices == [.layoutSimplified, .textRecognized])
        #expect(try PlainText.load(conversion.outputs[0]).contains("4711"))
    }

    @Test func filesWithoutTextAreRefused() async throws {
        let fixture = try Fixture()
        await #expect(throws: CodedError(.inputNoText)) { try await fixture.convert(" \n\n ", .txt, .pdf) }
        await #expect(throws: CodedError(.inputNoText)) { try await fixture.convert("<div></div>", .md, .txt) }
    }

    @Test func textEncodings() throws {
        let fixture = try Fixture()
        try #require("İğne\r\nx".data(using: .utf16)).write(to: fixture.input)
        let handle = try FileHandle(forReadingFrom: fixture.input)
        try TypeValidation.validate(handle, declared: .txt)
        #expect(try PlainText.load(fixture.input) == "İğne\nx")
        try Data([0x49, 0xFE, 0xDD, 0x6E]).write(to: fixture.input)
        #expect(throws: CodedError(.inputEncodingUnsupported)) {
            try TypeValidation.validate(FileHandle(forReadingFrom: fixture.input), declared: .txt)
        }
        #expect(throws: CodedError(.inputEncodingUnsupported)) { try PlainText.load(fixture.input) }
    }
}

@Suite struct PDFImageTests {
    private func makePDF(_ fixture: Fixture, password: String? = nil, rotation: Int = 0) throws {
        let options = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0 + "x"] as CFDictionary }
        var box = CGRect(x: 0, y: 0, width: 100, height: 50)
        let context = try #require(CGContext(fixture.input as CFURL, mediaBox: &box, options))
        for _ in 0..<3 {
            context.beginPage(mediaBox: &box)
            context.draw(try fixture.picture(), in: box)
            context.endPage()
        }
        context.closePDF()
        guard rotation != 0 else { return }
        let document = try #require(PDFDocument(url: fixture.input))
        for index in 0..<3 { document.page(at: index)?.rotation = rotation }
        try #require(document.dataRepresentation()).write(to: fixture.input)
    }

    @Test(arguments: [FileFormat.png, .jpg]) func eachPageBecomesAnImage(output: FileFormat) async throws {
        let fixture = try Fixture()
        try makePDF(fixture)
        let job = fixture.job(output, from: .pdf)
        let conversion = try await PDFImageConverter().convert(job)
        try await PDFImageConverter().verify(conversion, for: job)
        #expect(conversion.outputs.count == 3)
        let image = try fixture.open(conversion.outputs[2])
        #expect(image.width == 278 && image.height == 139)
        #expect(try fixture.colour(image, 0.25, 0.5) == "red")
    }

    @Test func rotatedPagesAreUpright() async throws {
        let fixture = try Fixture()
        try makePDF(fixture, rotation: 90)
        let image = try fixture.open(try await PDFImageConverter().convert(fixture.job(.png, from: .pdf)).outputs[0])
        #expect(image.width == 139 && image.height == 278)
        let colours = [try fixture.colour(image, 0.5, 0.75), try fixture.colour(image, 0.5, 0.25)]
        #expect(colours == ["red", "blue"])
    }

    @Test func protectedAndOversizedFilesAreRefused() async throws {
        let fixture = try Fixture()
        try makePDF(fixture, password: "u")
        await #expect(throws: CodedError(.pdfPasswordRequired)) { try await PDFImageConverter().convert(fixture.job(.png, from: .pdf)) }
        await #expect(throws: CodedError(.pdfPasswordRequired)) { try await DocumentConverter().convert(fixture.job(.txt, from: .pdf)) }
        try makePDF(fixture)
        var limits = Limits()
        limits.pdfPages = 2
        await #expect(throws: CodedError(.inputTooManyPages)) {
            try await PDFImageConverter().convert(fixture.job(.png, from: .pdf, limits: limits))
        }
        try Data("%PDF-1.7 broken".utf8).write(to: fixture.input)
        await #expect(throws: CodedError(.inputDamaged)) { try await PDFImageConverter().convert(fixture.job(.png, from: .pdf)) }
    }
}
