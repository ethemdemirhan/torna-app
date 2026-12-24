import AppKit
import FileSecurity
import Foundation
import Observability
import PDFKit
import Testing
@testable import Converters

@Suite struct PDFOfficeTests {
    /// Draws texts at fixed places, measured from the lower left corner.
    private func draw(_ fixture: Fixture, _ pages: [[(String, Double, Double)]], size: CGSize = CGSize(width: 600, height: 400), turns: Int = 0) throws {
        var box = CGRect(origin: .zero, size: size)
        let context = try #require(CGContext(fixture.input as CFURL, mediaBox: &box, nil))
        for page in pages {
            context.beginPDFPage(nil)
            for (text, x, y) in page {
                let font = NSFont(name: "Helvetica", size: 12) ?? .systemFont(ofSize: 12)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
                context.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        guard turns != 0 else { return }
        let document = try #require(PDFDocument(url: fixture.input))
        for index in 0..<document.pageCount { document.page(at: index)?.rotation = turns }
        #expect(document.write(to: fixture.input))
    }

    private func run(_ fixture: Fixture, _ output: FileFormat) async throws -> Conversion {
        let job = fixture.job(output, from: .pdf)
        let conversion = try await PDFOfficeConverter().convert(job)
        try await PDFOfficeConverter().verify(conversion, for: job)
        try TypeValidation.validate(FileHandle(forReadingFrom: conversion.outputs[0]), declared: output)
        return conversion
    }

    @Test func emptyCellsStayInTheirColumn() async throws {
        let fixture = try Fixture()
        try draw(fixture, [
            [("Bill", 50, 350), ("Name", 50, 300), ("Piece", 250, 300), ("Price", 400, 300), ("Şeker", 50, 280), ("4.5", 400, 280),
             ("Un", 50, 260), ("3", 250, 260), ("007", 400, 260), ("End", 50, 200)],
            [], [("third page", 50, 300)],
        ])
        let conversion = try await run(fixture, .xlsx)
        #expect(conversion.notices == [.layoutSimplified])
        let sheets = try XlsxFile.read(conversion.outputs[0], limits: Limits()).sheets
        #expect(sheets.map(\.name) == ["1", "3"])
        func texts(_ sheet: Sheet?) -> [[String]] { (sheet?.rows ?? []).map { $0.map(\.plainText) } }
        #expect(texts(sheets.first) == [["Bill"], ["Name", "Piece", "Price"], ["Şeker", "", "4.5"], ["Un", "3", "007"], ["End"]])
        #expect(sheets.first?.rows[2].last == .number(4.5, .general) && sheets.first?.rows[3].last == .text("007"))
    }

    private static let table = Document(blocks: [
        .heading(level: 1, [Span(text: "Satış")]),
        .table((0..<6).map { row in (0..<4).map { [Span(text: row == 0 ? "Sütun \($0)" : String(row * 100 + $0))] } }),
        .paragraph([Span(text: "End of the table")]),
    ])

    /// The system hands out some columns after all others.
    @Test func columnsThatArriveLateFindTheirRows() async throws {
        let fixture = try Fixture()
        try PDFWriter.write(Self.table, to: fixture.input) { _ in }
        let rows = try XlsxFile.read(try await run(fixture, .xlsx).outputs[0], limits: Limits()).sheets.first?.rows ?? []
        #expect(rows.count == 8 && rows[1].map(\.plainText) == (0..<4).map { "Sütun \($0)" })
        #expect(rows[2] == (0..<4).map { .number(Double(100 + $0), .general) } && rows[7] == [.text("End of the table")])
        let blocks = try DocumentConverter.read(fixture.job(.docx, from: .pdf)).blocks
        #expect(blocks == Self.table.blocks, "\(blocks.map(\.plainText))")
    }

    /// Two columns of running text are read one after the other.
    @Test func textColumnsStayApart() throws {
        let fixture = try Fixture()
        let left = (0..<6).map { ("Left column line number \($0) of the text", 40.0, 350.0 - Double($0) * 14) }
        let right = (0..<6).map { ("Right column line number \($0) of the text", 330.0, 350.0 - Double($0) * 14) }
        try draw(fixture, [left + right])
        let text = try DocumentConverter.read(fixture.job(.txt, from: .pdf)).blocks.map(\.plainText).joined(separator: " ")
        let last = try #require(text.range(of: "Left column line number 5")), first = try #require(text.range(of: "Right column line number 0"))
        #expect(last.upperBound <= first.lowerBound)
    }

    @Test func slidesKeepPlacesAndText() async throws {
        let fixture = try Fixture()
        try draw(fixture, [[("First & <line>", 50, 350), ("second line", 50, 336), ("Alone", 300, 100)], [("Next", 50, 300)]])
        let conversion = try await run(fixture, .pptx)
        #expect(conversion.notices == [.layoutSimplified])
        let document = try PptxReader.read(conversion.outputs[0], limits: Limits())
        #expect(document.blocks.map(\.plainText).filter { !$0.isEmpty } == ["First & <line>", "second line", "Alone", "Next"])

        let archive = try ZipArchive(FileHandle(forReadingFrom: conversion.outputs[0]), limits: Limits())
        for name in archive.names where name.hasSuffix(".xml") || name.hasSuffix(".rels") { _ = try XMLTree.parse(try #require(try archive.read(name))) }
        let tree = try XMLTree.parse(try #require(try archive.read("ppt/slides/slide1.xml"))).first("cSld")?.first("spTree")
        let shapes = tree?.all("sp") ?? []
        // Two near lines share one box.
        #expect(shapes.count == 2)
        let place = try #require(shapes.last?.first("spPr")?.first("xfrm")?.first("off"))
        let x = try #require(place.attributes["x"].flatMap(Double.init)), y = try #require(place.attributes["y"].flatMap(Double.init))
        #expect(abs(x / 12_700 - 300) < 3 && abs(y / 12_700 - 290) < 6, "\(x / 12_700) \(y / 12_700)")
    }

    @Test func scannedAndTurnedPagesBecomePictures() async throws {
        let fixture = try Fixture()
        try draw(fixture, [[("sideways", 50, 300)]], turns: 90)
        let turned = try await run(fixture, .pptx)
        #expect(turned.notices == [.layoutSimplified, .pagesAsPictures(1)])
        let archive = try ZipArchive(FileHandle(forReadingFrom: turned.outputs[0]), limits: Limits())
        let size = try XMLTree.parse(try #require(try archive.read("ppt/presentation.xml"))).first("sldSz")
        #expect(size?.attributes["cx"] == String(400 * 12_700) && size?.attributes["cy"] == String(600 * 12_700))
        #expect(try archive.read("ppt/media/image1.jpg")?.starts(with: [0xFF, 0xD8]) == true)

        try fixture.makePNG(alpha: false)
        _ = try await ImageConverter().convert(fixture.job(.pdf))
        try FileManager.default.removeItem(at: fixture.input)
        try FileManager.default.moveItem(at: fixture.job(.pdf).outputURL(), to: fixture.input)
        #expect(try await run(fixture, .pptx).notices == [.layoutSimplified, .pagesAsPictures(1)])
        await #expect(throws: CodedError(.inputNoText)) { try await run(fixture, .xlsx) }
    }

    /// Drawings are neither text nor pictures, but their slide must not be empty.
    @Test func drawingsBecomePictures() async throws {
        let fixture = try Fixture()
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try #require(CGContext(fixture.input as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.fillEllipse(in: box)
        context.endPDFPage()
        context.closePDF()
        #expect(try await run(fixture, .pptx).notices == [.layoutSimplified, .pagesAsPictures(1)])
    }

    @Test func extremePagesFitTheFormat() async throws {
        for size in [CGSize(width: 20, height: 9_000), CGSize(width: 14_000, height: 14_000)] {
            let fixture = try Fixture()
            try draw(fixture, [[("x marks the spot", 1, 5)]], size: size)
            let conversion = try await run(fixture, .pptx)
            let archive = try ZipArchive(FileHandle(forReadingFrom: conversion.outputs[0]), limits: Limits())
            let slide = try XMLTree.parse(try #require(try archive.read("ppt/presentation.xml"))).first("sldSz")
            for side in ["cx", "cy"] {
                let value = try #require(slide?.attributes[side].flatMap(Int.init))
                #expect((914_400...51_206_400).contains(value))
            }
        }
    }

    @Test func protectedAndDamagedFilesAreRefused() async throws {
        let fixture = try Fixture()
        try Data("%PDF-1.4 nothing".utf8).write(to: fixture.input)
        for output in [FileFormat.xlsx, .pptx] {
            await #expect(throws: CodedError(.inputDamaged)) { try await run(fixture, output) }
        }
        try draw(fixture, [[("a", 9, 9)], [("b", 9, 9)]])
        var limits = Limits()
        limits.pdfPages = 1
        for output in [FileFormat.xlsx, .pptx] {
            await #expect(throws: CodedError(.inputTooManyPages)) { try await PDFOfficeConverter().convert(fixture.job(output, from: .pdf, limits: limits)) }
        }
    }

    @Test func booksComeFromPDFToo() async throws {
        let fixture = try Fixture()
        try draw(fixture, [[("A page of a book", 50, 300)]])
        let job = fixture.job(.epub, from: .pdf)
        let conversion = try await DocumentConverter().convert(job)
        try await DocumentConverter().verify(conversion, for: job)
        #expect(try EpubFile.read(conversion.outputs[0], limits: Limits()).blocks.map(\.plainText) == ["A page of a book"])
    }
}
