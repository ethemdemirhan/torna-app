import AppKit
import FileSecurity
import Foundation
import Observability
import Testing
@testable import Converters

private let sample = Document(blocks: [
    .heading(level: 1, [Span(text: "Çalışma İlkeleri 🎵")]),
    .paragraph([Span(text: "Plain "), Span(text: "bold", isBold: true), Span(text: " and "), Span(text: "italic", isItalic: true),
                Span(text: " with a "), Span(text: "link", link: "https://example.com/a?b=1&c=2"), Span(text: " {\\x} <b> &amp;\nnext line")]),
    .listItem(level: 0, number: nil, [Span(text: "first")]),
    .listItem(level: 1, number: nil, [Span(text: "inner")]),
    .listItem(level: 0, number: nil, [Span(text: "back")]),
    .heading(level: 2, [Span(text: "Steps")]),
    .listItem(level: 0, number: 1, [Span(text: "one")]),
    .listItem(level: 0, number: 2, [Span(text: "two")]),
    .quote([Span(text: "between")]),
    .listItem(level: 0, number: 5, [Span(text: "five")]),
    .code("let a = 1\n  let b = 2"),
    .table([[[Span(text: "Name")], [Span(text: "Value")]], [[Span(text: "x | y")], [Span(text: "2 < 3", isBold: true)]]]),
    .paragraph([Span(text: "End")]),
])

/// Two slides, the first saved again later. `token` tells whether the file is protected.
func oldPresentation(_ token: Int = 0xE391_C05F, repeats: Int = 0) -> Data {
    func atom(_ kind: Int, _ content: Data, _ flags: Int = 0) -> Data { joined(little(flags, 2), little(kind, 2), little(content.count, 4), content) }
    func box(_ kind: Int, _ content: Data, _ instance: Int = 0) -> Data { atom(kind, content, instance << 4 | 0xF) }
    func text(_ kind: Int, _ text: String) -> Data { joined(atom(3_999, little(kind, 4)), atom(4_000, wide(text))) }
    // The newest save replaces the first slide, and the list of the outline holds the title of the second.
    let old = box(1_006, text(4, "old"))
    let first = box(1_006, box(1_036, box(0xF002, atom(0xF00D, joined(text(0, "Başlık"), text(1, "one\rtwo\u{B}more"))))))
    let second = box(1_006, box(1_036, Data()))
    func persist(_ number: Int) -> Data { atom(1_011, joined(little(number, 4), Data(count: 16))) }
    let outline = joined((0..<repeats).reduce(Data()) { all, _ in all + persist(1) }, persist(1), persist(2), atom(3_999, little(6, 4)), atom(4_008, Data("Second".utf8)))
    let document = box(1_000, joined(box(4_080, joined(persist(1), text(0, "master")), 1), box(4_080, outline)))
    var stream = joined(document, old)
    func save(_ places: [(Int, Int)], before: Int) -> Int {
        var list = Data()
        for (number, place) in places { list += joined(little(1 << 20 | number, 4), little(place, 4)) }
        let directory = stream.count
        stream += atom(6_002, list)
        let edit = stream.count
        stream += atom(4_085, joined(little(0, 4), little(0, 4), little(before, 4), little(directory, 4), Data(count: 12)))
        return edit
    }
    let place = document.count
    stream += second
    let earlier = save([(1, place), (2, place + old.count)], before: 0)
    let newer = stream.count
    stream += first
    let last = save([(1, newer)], before: earlier)
    return compound([("PowerPoint Document", stream), ("Current User", joined(little(0, 2), little(4_086, 2), little(20, 4), little(20, 4), little(token, 4), little(last, 4), Data(count: 8)))])
}

@Suite struct RichDocumentTests {
    private func read(_ data: Data, _ format: FileFormat) throws -> Document {
        let fixture = try Fixture()
        try data.write(to: fixture.input)
        try TypeValidation.validate(FileHandle(forReadingFrom: fixture.input), declared: format)
        return try DocumentConverter.read(fixture.job(.txt, from: format))
    }

    private func html(_ text: String) throws -> Document { try read(Data(text.utf8), .html) }
    private func rtf(_ text: String) throws -> Document { try read(Data("{\\rtf1\\ansi\\ansicpg1254\\uc1 \(text)}".utf8), .rtf) }

    @Test func writtenFilesReadBackUnchanged() throws {
        for (data, format) in [(Data(HTMLWriter.write(sample).utf8), FileFormat.html), (try RTFWriter.write(sample), .rtf), (try EpubFile.write(sample), .epub)] {
            let result = try read(data, format)
            #expect(result.notices.isEmpty)
            #expect(result.blocks.count == sample.blocks.count, "\(format)")
            for (block, expected) in zip(result.blocks, sample.blocks) { #expect(block == expected, "\(format)") }
        }
    }

    @Test(arguments: [FileFormat.rtf, .html, .epub, .docx]) func everyPairWorks(_ from: FileFormat) async throws {
        let fixture = try Fixture()
        let data = switch from {
        case .rtf: try RTFWriter.write(sample)
        case .html: Data(HTMLWriter.write(sample).utf8)
        case .epub: try EpubFile.write(sample)
        default: try DocxWriter.write(sample)
        }
        try data.write(to: fixture.input)
        for to in FormatCatalog.outputs(for: from) {
            let job = fixture.job(to, from: from)
            let conversion = try await DocumentConverter().convert(job)
            try await DocumentConverter().verify(conversion, for: job)
            try TypeValidation.validate(FileHandle(forReadingFrom: conversion.outputs[0]), declared: to)
        }
    }

    // MARK: RTF

    /// The text system of macOS is a second, independent opinion, in both directions.
    @Test func systemAgreesAboutRTF() throws {
        let text = try NSAttributedString(data: RTFWriter.write(sample), options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        for part in ["Çalışma İlkeleri 🎵", "bold", "{\\x} <b> &amp;", "2 < 3"] { #expect(text.string.contains(part), "\(part)") }
        let link = (text.string as NSString).range(of: "link").location
        #expect((text.attribute(.link, at: link, effectiveRange: nil) as? URL)?.absoluteString == "https://example.com/a?b=1&c=2")

        func list(_ part: String) -> NSTextList? {
            let place = (text.string as NSString).range(of: part).location
            return (text.attribute(.paragraphStyle, at: place, effectiveRange: nil) as? NSParagraphStyle)?.textLists.last
        }
        #expect(list("five")?.startingItemNumber == 5 && list("five")?.isOrdered == true)
        #expect(list("first")?.isOrdered == false && list("between") == nil)

        let source = NSMutableAttributedString(string: "Güneş ", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        source.append(NSAttributedString(string: "kalın Ω 🎵", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
        source.append(NSAttributedString(string: "\nikinci"))
        let data = try #require(source.rtf(from: NSRange(location: 0, length: source.length)))
        #expect(try read(data, .rtf).blocks == [
            .paragraph([Span(text: "Güneş "), Span(text: "kalın Ω 🎵", isBold: true)]), .paragraph([Span(text: "ikinci")])])
    }

    @Test func otherAlphabetsAndHiddenPartsOfRTF() throws {
        #expect(try rtf("{\\fonttbl{\\f0 A;}{\\f1\\fcharset204 B;}}\\'fe\\'dd {\\f1\\'cf\\'f0}\\u1088 ?\\u-10180 ?\\u-8393 ?").blocks
            == [.paragraph([Span(text: "şİ Прр🌷")])])
        let lossy = try rtf("""
            {\\info{\\title secret}}{\\header top}seen{\\v hidden}{\\*\\unknown x}{\\pict\\pngblip 89504e47}{\\footnote note}\
            {\\object{\\*\\objdata 0102}{\\result r}}{\\field{\\*\\fldinst{HYPERLINK "file:///etc/hosts"}}{\\fldrslt{ go}}}\\bin3 }}}\\par
            """)
        #expect(lossy.blocks == [.paragraph([Span(text: "seen go")])])
        #expect(lossy.notices == [.imagesDropped(1), .contentDropped])
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try rtf(String(repeating: "{", count: 5_000)) }
        #expect(throws: CodedError(.inputDamaged)) { try rtf("{open") }
    }

    @Test func foldersOfRTFDAreRead() throws {
        let fixture = try Fixture()
        let folder = fixture.folder.appending(path: "a.rtfd")
        let picture = NSTextAttachment()
        picture.fileWrapper = FileWrapper(regularFileWithContents: Data([1, 2, 3]))
        picture.fileWrapper?.preferredFilename = "p.png"
        let text = NSMutableAttributedString(string: "before ")
        text.append(NSAttributedString(attachment: picture))
        text.append(NSAttributedString(string: " after"))
        try text.rtfdFileWrapper(from: NSRange(location: 0, length: text.length))?.write(to: folder, originalContentsURL: nil)
        let opened = try FileAccess.open(folder, as: .rtfd, maximumBytes: 10_000)
        try TypeValidation.validate(opened.handle, declared: .rtfd)
        let document = try DocumentConverter.read(ConversionJob(
            input: folder.appending(path: "TXT.rtf"), inputFormat: .rtfd, output: .txt, folder: fixture.folder, limits: Limits()))
        #expect(document.notices == [.imagesDropped(1)])
        let content = try #require(document.blocks.first?.plainText)
        #expect(content.hasPrefix("before") && content.hasSuffix("after"), "\(content)")

        // Neither the folder nor the text inside may be a link to somewhere else.
        let link = fixture.folder.appending(path: "link.rtfd"), trap = fixture.folder.appending(path: "trap.rtfd")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        try FileManager.default.createDirectory(at: trap, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: trap.appending(path: "TXT.rtf"), withDestinationURL: folder.appending(path: "TXT.rtf"))
        for url in [link, trap] {
            #expect(throws: CodedError(.inputSymlinkRejected)) { try FileAccess.open(url, as: .rtfd, maximumBytes: 10_000) }
        }
    }

    // MARK: HTML

    @Test func untidyPagesAreUnderstood() throws {
        let page = """
            <!doctype html><html><head><title>T</title><style>p{}</style><script>if (a < b) { document.write("<p>no</p>") }</script></head>
            <BODY onload=x()><H1>A &amp; B</h1><p>one<p>two &nbsp;<b>bo<i>th</b></i> &euro;&#8364;&#x20AC; &unknown; a&b
            <ul><li>x<li>y<ol start=3><li>z</ol></ul>
            <table><tr><td>1<td>2<tr><td>3</table><div style="display: none">hidden</div>tail<br>end
            <a href="JavaScript:alert(1)">go</a> <a href='https://example.com'>site</a></body></html>
            """
        let document = try html(page)
        #expect(document.blocks == [
            .heading(level: 1, [Span(text: "A & B")]), .paragraph([Span(text: "one")]),
            .paragraph([Span(text: "two \u{A0}"), Span(text: "bo", isBold: true), Span(text: "th", isBold: true, isItalic: true), Span(text: " €€€ &unknown; a&b")]),
            .listItem(level: 0, number: nil, [Span(text: "x")]), .listItem(level: 0, number: nil, [Span(text: "y")]),
            .listItem(level: 1, number: 3, [Span(text: "z")]),
            .table([[[Span(text: "1")], [Span(text: "2")]], [[Span(text: "3")]]]),
            .paragraph([Span(text: "tail\nend go "), Span(text: "site", link: "https://example.com")]),
        ])
        #expect(document.notices == [.contentDropped])
    }

    @Test func nothingOfAPageIsLoaded() throws {
        let document = try html("<p>a<img src='http://example.com/x.png'><iframe src='file:///etc/hosts'>in</iframe><!-- <p>no</p> -->b</p><svg><text>s</text></svg>")
        #expect(document.blocks == [.paragraph([Span(text: "ab")])])
        #expect(document.notices == [.imagesDropped(1), .contentDropped])
        let written = HTMLWriter.write(Document(blocks: [.paragraph([Span(text: "<script>x</script>", link: "javascript:x")])]))
        #expect(!written.contains("<script") && !written.contains("javascript:"))
    }

    @Test func otherEncodingsNeedTheirName() throws {
        let text = "<html><head><meta charset=\"windows-1254\"></head><body>şığ</body></html>"
        #expect(try read(try #require(text.data(using: .windowsCP1254)), .html).blocks == [.paragraph([Span(text: "şığ")])])
        #expect(throws: CodedError(.inputEncodingUnsupported)) { try read(Data([0x3C, 0x70, 0x3E, 0xFE, 0xF0]), .html) }
        #expect(throws: CodedError(.inputTypeMismatch)) { try html("no tags at all") }
    }

    @Test func hostilePagesEndQuickly() throws {
        for piece in ["<div>", "<b>", "<", "<a b", "<!--", "<script>", "<table><tr><td>", "<ul><li>", "&", "</p>", "<svg>", "<iframe>", "<x a=\""] {
            let time = try ContinuousClock().measure { _ = try html("<p>x</p>" + String(repeating: piece, count: 20_000)) }
            #expect(time < .seconds(2), "\(piece) took \(time)")
        }
    }

    // MARK: EPUB

    private func book(_ parts: [String: String] = [:], page: String = "<html><body><p>text</p></body></html>") throws -> Data {
        var zip = ZipWriter()
        try zip.add("mimetype", Data(EpubFile.kind.utf8), isStored: true)
        let all = [
            "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"a/b.opf\"/></rootfiles></container>",
            "a/b.opf": "<package><manifest><item id=\"p\" href=\"../pages/a%20b.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"p\"/></spine></package>",
            "pages/a b.xhtml": page,
        ].merging(parts) { $1 }
        for (name, text) in all.sorted(by: { $0.key < $1.key }) { try zip.add(name, text) }
        return zip.finish()
    }

    /// A page or slide that is named again and again would make a small file endless.
    @Test func partsAreReadOnce() throws {
        let spine = String(repeating: "<itemref idref=\"p\"/>", count: 50)
        let package = "<package><manifest><item id=\"p\" href=\"../pages/a%20b.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine>\(spine)</spine></package>"
        let document = try read(book(["a/b.opf": package]), .epub)
        #expect(document.blocks == [.paragraph([Span(text: "text")])] && document.notices == [.contentDropped])

        var zip = ZipWriter()
        try zip.add("[Content_Types].xml", "<Types/>")
        try zip.add("ppt/presentation.xml", "<p xmlns:r=\"r\"><sldIdLst>\(String(repeating: "<sldId id=\"1\" r:id=\"a\"/>", count: 50))</sldIdLst></p>")
        try zip.add("ppt/_rels/presentation.xml.rels", "<R><Relationship Id=\"a\" Target=\"slides/slide1.xml\"/></R>")
        try zip.add("ppt/slides/slide1.xml", "<sld><cSld><spTree/></cSld></sld>")
        let data = zip.finish()
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try read(data, .pptx) }
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try read(oldPresentation(repeats: 500), .ppt) }
    }

    @Test func booksOfOthersAreRead() throws {
        let page = "<?xml version=\"1.0\"?><!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\"><html><body><h2>One</h2><p>a<img src=\"x.png\"/></p></body></html>"
        let document = try read(book(page: page), .epub)
        #expect(document.blocks == [.heading(level: 2, [Span(text: "One")]), .paragraph([Span(text: "a")])])
        #expect(document.notices == [.imagesDropped(1)])
        func encryption(_ algorithm: String) -> [String: String] {
            ["META-INF/encryption.xml": "<encryption><EncryptedData><EncryptionMethod Algorithm=\"\(algorithm)\"/></EncryptedData></encryption>"]
        }
        #expect(try read(book(encryption("http://www.idpf.org/2008/embedding")), .epub).hasText)
        #expect(throws: CodedError(.inputProtected)) { try read(book(encryption("http://www.w3.org/2001/04/xmlenc#aes128-cbc")), .epub) }
        #expect(throws: CodedError(.inputArchiveUnsafe)) {
            try read(book(["META-INF/container.xml": "<!DOCTYPE a [<!ENTITY x SYSTEM \"file:///etc/hosts\">]><a>&x;</a>"]), .epub)
        }
    }

    // MARK: Presentations

    @Test func slidesKeepTheirOrder() throws {
        func slide(_ content: String, _ attributes: String = "") -> String {
            "<p:sld xmlns:p=\"p\" xmlns:a=\"a\" xmlns:r=\"r\" \(attributes)><p:cSld><p:spTree>\(content)</p:spTree></p:cSld></p:sld>"
        }
        func shape(_ kind: String?, _ lines: [String]) -> String {
            "<p:sp><p:nvSpPr><p:nvPr>\(kind.map { "<p:ph type=\"\($0)\"/>" } ?? "")</p:nvPr></p:nvSpPr><p:txBody>\(lines.map { "<a:p>\($0)</a:p>" }.joined())</p:txBody></p:sp>"
        }
        func run(_ text: String, _ look: String = "") -> String { "<a:r><a:rPr \(look)><a:hlinkClick r:id=\"h\"/></a:rPr><a:t>\(text)</a:t></a:r>" }
        var zip = ZipWriter()
        for (name, text) in [
            ("[Content_Types].xml", "<Types/>"),
            ("ppt/presentation.xml", "<p:presentation xmlns:p=\"p\" xmlns:r=\"r\"><p:sldIdLst><p:sldId id=\"256\" r:id=\"r2\"/><p:sldId id=\"257\" r:id=\"r1\"/><p:sldId id=\"258\" r:id=\"r3\"/></p:sldIdLst></p:presentation>"),
            ("ppt/_rels/presentation.xml.rels", "<R><Relationship Id=\"r1\" Target=\"slides/slide1.xml\"/><Relationship Id=\"r2\" Target=\"slides/slide2.xml\"/><Relationship Id=\"r3\" Target=\"/ppt/slides/slide3.xml\"/></R>"),
            ("ppt/slides/slide1.xml", slide(shape(nil, [run("free")]) + "<p:pic/>" + shape("sldNum", ["<a:fld><a:t>7</a:t></a:fld>"]))),
            ("ppt/slides/slide2.xml", slide(shape("body", [run("one"), "<a:pPr lvl=\"1\"/>" + run("two", "b=\"1\"")]) + shape("title", [run("Title")]))),
            ("ppt/slides/_rels/slide2.xml.rels", "<R><Relationship Id=\"h\" Target=\"https://example.com\"/></R>"),
            ("ppt/slides/slide3.xml", slide(shape(nil, [run("hidden")]), "show=\"0\"")),
        ] { try zip.add(name, text) }
        let document = try read(zip.finish(), .pptx)
        let link = "https://example.com"
        #expect(document.blocks == [
            .heading(level: 1, [Span(text: "Title", link: link)]), .listItem(level: 0, number: nil, [Span(text: "one", link: link)]),
            .listItem(level: 1, number: nil, [Span(text: "two", isBold: true, link: link)]), .rule, .paragraph([Span(text: "free")]),
        ])
        #expect(document.notices == [.layoutSimplified, .imagesDropped(1), .contentDropped])
    }

    @Test func oldPresentationsAreRead() throws {
        func file(_ token: Int) -> Data { oldPresentation(token) }
        #expect(try read(file(0xE391_C05F), .ppt).blocks == [
            .heading(level: 1, [Span(text: "Başlık")]), .listItem(level: 0, number: nil, [Span(text: "one")]),
            .listItem(level: 0, number: nil, [Span(text: "two\nmore")]), .heading(level: 1, [Span(text: "Second")])])
        #expect(throws: CodedError(.inputProtected)) { try read(file(0xF3D1_C4DF), .ppt) }
        #expect(throws: CodedError(.inputTypeMismatch)) { try read(compound([("Workbook", Data(count: 9))]), .ppt) }
        let whole = file(0xE391_C05F)
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var data = whole
            for _ in 0..<6 { data[Int.random(in: 8..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            do { _ = try read(data, .ppt) } catch { #expect(error is CodedError) }
        }
    }

    // MARK: Pages

    @Test func onlyThePreviewOfPagesIsUsed() async throws {
        let fixture = try Fixture()
        try await fixture.make(.jpg, images: [try fixture.picture()])
        let picture = try Data(contentsOf: fixture.input)
        func file(_ parts: [String: Data]) throws -> Data {
            var zip = ZipWriter()
            for (name, data) in parts.merging(["Index/Document.iwa": Data([1])], uniquingKeysWith: { $1 }).sorted(by: { $0.key < $1.key }) { try zip.add(name, data) }
            return zip.finish()
        }
        try file(["preview.jpg": picture]).write(to: fixture.input)
        for output in FormatCatalog.outputs(for: .pages) {
            let job = fixture.job(output, from: .pages)
            try TypeValidation.validate(FileHandle(forReadingFrom: job.input), declared: .pages)
            let conversion = try await PagesConverter().convert(job)
            try await PagesConverter().verify(conversion, for: job)
            #expect(conversion.notices == [.previewOnly])
        }
        try file([:]).write(to: fixture.input)
        await #expect(throws: CodedError(.previewUnavailable)) { try await PagesConverter().convert(fixture.job(.pdf, from: .pages)) }
    }

    /// Folders that macOS ships.
    @Test func readsRealFolders() throws {
        let url = URL(filePath: "/Applications/Pages.app/Contents/Resources/document.rtfd")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let fixture = try Fixture()
        let opened = try FileAccess.open(url, as: .rtfd, maximumBytes: 10_000_000)
        try TypeValidation.validate(opened.handle, declared: .rtfd)
        _ = try DocumentConverter.read(ConversionJob(
            input: url.appending(path: "TXT.rtf"), inputFormat: .rtfd, output: .txt, folder: fixture.folder, limits: Limits()))
    }
}
