import FileSecurity
import Foundation
import Observability
import PDFKit
import Testing
@testable import Converters

private let sample = Workbook(sheets: [
    Sheet(name: "Göl", rows: [
        [.text("Name"), .text("Değer"), .text("When")],
        [.text("a \"b\", c;\nnext  line "), .number(12.5, .general), .number(46_379, .date)],
        [], [.flag(true), .empty, .number(0.125, .percent), .number(46_379.5, .dateTime), .number(0.75, .time)],
        [.text("007"), .number(-3, .general), .number(1e-7, .general), .number(12_345_678_901_234, .general)],
    ]),
    Sheet(name: "Empty"), Sheet(name: "Second", rows: [[.text("<&> ş")]]),
])

func little(_ value: Int, _ length: Int) -> Data { Data((0..<length).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }

/// Builds a file as Excel 97 did, with every stream in large sectors.
func compound(_ streams: [(String, Data)]) -> Data {
    let padded = streams.map { $0.1 + Data(count: max(4_096, ($0.1.count + 511) / 512 * 512) - $0.1.count) }
    var table: [Int] = [0xFFFF_FFFD, 0xFFFF_FFFE]
    var starts: [Int] = []
    for data in padded {
        starts.append(table.count)
        for index in 0..<data.count / 512 { table.append(index == data.count / 512 - 1 ? 0xFFFF_FFFE : table.count + 1) }
    }
    func entry(_ name: String, _ kind: Int, _ start: Int, _ size: Int) -> Data {
        let units = wide(name)
        return joined(units, Data(count: 64 - units.count), little(units.count + 2, 2), little(kind, 1), Data(count: 49),
                      little(start, 4), little(size, 4), Data(count: 4))
    }
    var directory = entry("Root Entry", 5, 0xFFFF_FFFE, 0)
    for (index, stream) in streams.enumerated() { directory += entry(stream.0, 2, starts[index], padded[index].count) }
    directory += Data(count: 512 - directory.count)
    var header = joined(Data(CompoundFile.signature), Data(count: 16), little(0x3E, 2), little(3, 2), little(0xFFFE, 2), little(9, 2), little(6, 2))
    header += joined(Data(count: 10), little(1, 4), little(1, 4), Data(count: 4), little(4_096, 4), little(0xFFFF_FFFE, 4), little(0, 4))
    header += joined(little(0xFFFF_FFFE, 4), little(0, 4), little(0, 4), Data(repeating: 0xFF, count: 108 * 4))
    var numbers = Data()
    for number in table { numbers += little(number, 4) }
    numbers += Data(repeating: 0xFF, count: 512 - numbers.count)
    return joined(header, numbers, directory, padded.reduce(Data()) { $0 + $1 })
}

private func record(_ kind: Int, _ content: Data) -> Data { little(kind, 2) + little(content.count, 2) + content }
private func double(_ value: Double) -> Data { little(Int(bitPattern: UInt(value.bitPattern)), 8) }

func joined(_ parts: Data...) -> Data { parts.reduce(Data()) { $0 + $1 } }
func wide(_ text: String) -> Data { Data(text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }) }
private func place(_ row: Int, _ column: Int, _ look: Int = 0) -> Data { joined(little(row, 2), little(column, 2), little(look, 2)) }

func xls(extra: Data = Data(), sheets: Int = 1) -> Data {
    let begin = record(0x809, joined(little(0x600, 2), little(5, 2), Data(count: 12)))
    let end = record(0x0A, Data())
    // The second text is cut in the middle, and its rest is written with two bytes per letter.
    let strings = joined(little(2, 4), little(2, 4), little(4, 2), Data([0]), Data("Name".utf8), little(6, 2), Data([0]), Data("Gol".utf8))
    let rest = joined(Data([1]), wide("ü ş"))
    var looks = Data()
    for format in [0, 14, 164, 10] { looks += record(0xE0, joined(little(0, 2), little(format, 2), Data(count: 16))) }
    let format = record(0x41E, joined(little(164, 2), little(11, 2), Data([0]), Data("[h]:mm:ss\\@".utf8)))
    var cells = joined(record(0xFD, place(0, 0) + little(0, 4)), record(0xFD, place(0, 1) + little(1, 4)))
    cells += record(0x203, place(1, 0) + double(12.5))
    cells += record(0x27E, place(1, 1, 1) + little(46_379 << 2 | 2, 4))
    cells += record(0xBD, joined(little(2, 2), little(0, 2), little(0, 2), little(-7 << 2 | 3, 4), little(3, 2), little(0x3FE0_0000, 4), little(1, 2)))
    cells += record(0x205, place(3, 0) + Data([1, 0]))
    cells += record(0x205, place(3, 1) + Data([7, 1]))
    cells += record(0x06, joined(place(4, 0), double(42), Data(count: 6)))
    cells += record(0x06, joined(place(4, 1), Data([0, 0, 0, 0, 0, 0, 0xFF, 0xFF]), Data(count: 6)))
    cells += record(0x207, joined(little(4, 2), Data([0]), Data("text".utf8)))
    cells += record(0x203, place(4, 2, 2) + double(1.5))
    // A chart inside the sheet holds cells of its own.
    cells += joined(begin, record(0x203, place(9, 9) + double(1)), end)
    let name = joined(Data([5, 0]), Data("Tabel".utf8))
    func globals(_ offset: Int) -> Data {
        let sheet = record(0x85, joined(little(offset, 4), Data([0, 0]), name))
        return joined(begin, extra, looks, format, (0..<sheets).reduce(Data()) { all, _ in all + sheet }, record(0xFC, strings), record(0x3C, rest), end)
    }
    return compound([("Workbook", joined(globals(globals(0).count), begin, cells, end))])
}

@Suite struct TableTests {
    private func read(_ fixture: Fixture, _ data: Data, _ format: FileFormat, _ limits: Limits = Limits()) throws -> Workbook {
        try data.write(to: fixture.input)
        try TypeValidation.validate(FileHandle(forReadingFrom: fixture.input), declared: format)
        return try TableConverter.read(fixture.input, format, limits)
    }

    private func convert(_ fixture: Fixture, _ data: Data, _ from: FileFormat, _ to: FileFormat) async throws -> Conversion {
        try data.write(to: fixture.input)
        let job = fixture.job(to, from: from)
        let conversion = try await TableConverter().convert(job)
        try await TableConverter().verify(conversion, for: job)
        return conversion
    }

    /// A small file could otherwise ask for the same sheet thousands of times.
    @Test func sheetsAreReadOnce() throws {
        let fixture = try Fixture()
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try read(fixture, xls(sheets: 200), .xls) }
        let sheets = (0..<50).map { "<sheet name=\"s\($0)\" sheetId=\"\($0 + 1)\" r:id=\"a\"/>" }.joined()
        var zip = ZipWriter()
        try zip.add("[Content_Types].xml", "<Types/>")
        try zip.add("xl/_rels/workbook.xml.rels", "<R><Relationship Id=\"a\" Type=\"x/worksheet\" Target=\"s.xml\"/></R>")
        try zip.add("xl/s.xml", "<worksheet><sheetData><row><c><v>1</v></c></row></sheetData></worksheet>")
        try zip.add("xl/workbook.xml", "<workbook xmlns:r=\"r\"><sheets>\(sheets)</sheets></workbook>")
        #expect(throws: CodedError(.inputArchiveUnsafe)) { try read(fixture, zip.finish(), .xlsx) }
    }

    @Test func allSheetsShareOneLimit() throws {
        let fixture = try Fixture()
        let sheet = Sheet(name: "a", rows: [[.text("a"), .text("b"), .text("c")]])
        let book = Workbook(sheets: [sheet, sheet, sheet])
        var limits = Limits()
        for (data, format) in [(try XlsxFile.write(book), FileFormat.xlsx), (try OdsFile.write(book), .ods)] {
            limits.tableCells = 12
            #expect(try read(fixture, data, format, limits).sheets.count == 3)
            limits.tableCells = 11
            #expect(throws: CodedError(.inputTooLarge)) { try read(fixture, data, format, limits) }
        }
    }

    @Test func openMarksInSubtitlesEndQuickly() throws {
        for piece in ["<", "{\\", "<b", "{"] {
            let text = "1\n00:00:01,000 --> 00:00:02,000\n" + String(repeating: piece, count: 100_000) + "\n"
            let time = try ContinuousClock().measure { _ = try Subtitles.read(text, .srt) }
            #expect(time < .seconds(5), "\(piece) \(time)")
        }
    }

    @Test func writtenTablesReadBackUnchanged() throws {
        let fixture = try Fixture()
        for (data, format) in [(try XlsxFile.write(sample), FileFormat.xlsx), (try OdsFile.write(sample), .ods)] {
            let result = try read(fixture, data, format)
            #expect(result.notices.isEmpty)
            #expect(result.sheets.map(\.name) == ["Göl", "Empty", "Second"])
            for (sheet, expected) in zip(result.sheets, sample.sheets) {
                #expect(sheet.rows.count == expected.rows.count)
                for (row, other) in zip(sheet.rows, expected.rows) {
                    #expect(row.count == other.count)
                    for (cell, wanted) in zip(row, other) {
                        if case .number(let value, let style) = cell, case .number(let target, let look) = wanted {
                            #expect(abs(value - target) < 1e-9 && style == look, "\(format)")
                        } else { #expect(cell == wanted, "\(format)") }
                    }
                }
            }
        }
    }

    @Test func everySheetBecomesOneTextFile() async throws {
        let fixture = try Fixture()
        let conversion = try await convert(fixture, XlsxFile.write(sample), .xlsx, .csv)
        #expect(conversion.outputs.count == 2)
        let text = try String(contentsOf: conversion.outputs[0], encoding: .utf8)
        #expect(try Data(contentsOf: conversion.outputs[0]).starts(with: [0xEF, 0xBB, 0xBF]), "other programs need the mark for ğ")
        #expect(text.trimmingPrefix("\u{FEFF}") == """
            Name,Değer,When
            "a ""b"", c;\nnext  line ",12.5,2026-12-23

            TRUE,,12.5%,2026-12-23 12:00:00,18:00:00
            007,-3,1e-07,12345678901234\n
            """)
    }

    @Test(arguments: [",", ";", "\t", "|"]) func separatorsAreFound(_ separator: String) throws {
        let fixture = try Fixture()
        let text = "a\(separator)\"b, c; d\"\(separator)1,5\r\n2\(separator)\"x\"\"y\n\"\(separator)\r\n"
        let rows = try read(fixture, Data(text.utf8), .csv).sheets[0].rows
        // One comma inside a number does not count as often as the real separator.
        if separator != "," { #expect(rows == [[.text("a"), .text("b, c; d"), .text("1,5")], [.text("2"), .text("x\"y\n"), .empty]]) }
        #expect(rows.count == 2 && rows[1][1] == .text("x\"y\n"))
        #expect(try read(fixture, Data("sep=;\na;b,c,d\n".utf8), .csv).sheets[0].rows == [[.text("a"), .text("b,c,d")]])
    }

    @Test func onlyHarmlessNumbersAreRecognized() {
        for text in ["12", "-0.5", "0", "123456789012345"] { #expect(Cell.text(text).recognized == .number(Double(text) ?? .nan, .general)) }
        for text in ["007", "+90", "1,5", "1.", "1e5", "1234567890123456", "", "-", "0x10", "NaN"] { #expect(Cell.text(text).recognized == .text(text)) }
    }

    @Test func textsNeverBecomeFormulas() async throws {
        let fixture = try Fixture()
        let texts = ["=1+1", "@SUM(A1)", "+cmd|' /C calc'!A0", " =A1", "-5 °C", "+90 555", "a=b"]
        let book = Workbook(sheets: [Sheet(name: "x", rows: texts.map { [.text($0)] })])
        let conversion = try await convert(fixture, XlsxFile.write(book), .xlsx, .tsv)
        #expect(conversion.notices == [.formulasGuarded])
        let lines = try CSVFile.read(conversion.outputs[0], .tsv, limits: Limits()).sheets[0].rows.map { $0[0].plainText }
        #expect(lines == ["'=1+1", "'@SUM(A1)", "'+cmd|' /C calc'!A0", "' =A1", "-5 °C", "+90 555", "a=b"])
        // Going the other way, a formula of a text file stays a text.
        let back = try await convert(fixture, Data("=1+1,2\n".utf8), .csv, .xlsx)
        let sheet = try #require(try ZipArchive(FileHandle(forReadingFrom: back.outputs[0]), limits: Limits()).read("xl/worksheets/sheet1.xml"))
        #expect(!String(decoding: sheet, as: UTF8.self).contains("<f>"))
    }

    @Test func datesFollowTheRulesOfSpreadsheets() {
        for (serial, text) in [(1.0, "1900-01-01"), (59, "1900-02-28"), (61, "1900-03-01"), (36_585, "2000-02-29"), (46_379, "2026-12-23"), (2_958_465, "9999-12-31")] {
            #expect(CellDate.text(serial, .date) == text)
            #expect(CellDate.serial(text)?.value == serial)
        }
        #expect(CellDate.text(-1, .date) == nil && CellDate.text(3e9, .date) == nil)
        for (format, style) in [("dd.mm.yyyy", CellStyle.date), ("[$-41F]d mmmm yyyy;@", .date), ("h:mm", .time), ("[h]:mm:ss", .time),
                                ("yyyy-mm-dd hh:mm", .dateTime), ("0.00%", .percent), ("#,##0.00 \"days\"", .general), ("[Red]0", .general), ("General", .general)] {
            #expect(CellDate.style(format) == style, "\(format)")
        }
    }

    @Test func oldExcelFilesAreRead() async throws {
        let fixture = try Fixture()
        let book = try read(fixture, xls(), .xls)
        #expect(book.sheets == [Sheet(name: "Tabel", rows: [
            [.text("Name"), .text("Golü ş")], [.number(12.5, .general), .number(46_379, .date)], [.number(-0.07, .general), .number(0.5, .percent)],
            [.flag(true), .text("#DIV/0!")], [.number(42, .general), .text("text"), .number(1.5, .time)],
        ])])
        #expect(book.notices == [.cellsSimplified])
        for output in FormatCatalog.outputs(for: .xls) { _ = try await convert(fixture, xls(), .xls, output) }
        #expect(throws: CodedError(.inputProtected)) { try read(fixture, xls(extra: record(0x2F, Data(count: 54))), .xls) }
        #expect(throws: CodedError(.inputTypeMismatch)) { try read(fixture, compound([("WordDocument", Data(count: 10))]), .xls) }
        #expect(throws: CodedError(.inputTypeUnsupported)) { try read(fixture, compound([("Book", Data(count: 10))]), .xls) }
        #expect(throws: CodedError(.inputProtected)) { try read(fixture, compound([("EncryptedPackage", Data(count: 10))]), .xlsx) }
    }

    @Test func damagedOldFilesEndWithACode() throws {
        let fixture = try Fixture()
        let whole = xls()
        var random = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            var data = whole
            for _ in 0..<Int.random(in: 1...8, using: &random) { data[Int.random(in: 8..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            do { _ = try read(fixture, data, .xls) } catch { #expect(error is CodedError) }
        }
        // A chain of sectors that ends where it began.
        var circle = whole
        circle.replaceSubrange(512 + 8..<512 + 12, with: little(2, 4))
        #expect(throws: CodedError.self) { try read(fixture, circle, .xls) }
    }

    @Test func hugeAreasAreRefused() throws {
        let fixture = try Fixture()
        func sheet(_ cells: String) throws -> Data {
            var zip = ZipWriter()
            try zip.add("[Content_Types].xml", "<Types/>")
            try zip.add("xl/workbook.xml", "<workbook xmlns:r=\"r\"><sheets><sheet name=\"a\" r:id=\"1\"/></sheets></workbook>")
            try zip.add("xl/_rels/workbook.xml.rels", "<R><Relationship Id=\"1\" Type=\"x/worksheet\" Target=\"s.xml\"/></R>")
            try zip.add("xl/s.xml", "<worksheet><sheetData>\(cells)</sheetData></worksheet>")
            return zip.finish()
        }
        let wide = (1...400).map { "<row r=\"\($0)\"><c r=\"XFD\($0)\"><v>1</v></c></row>" }.joined()
        #expect(throws: CodedError(.inputTooLarge)) { try read(fixture, sheet(wide), .xlsx) }
        for cell in ["<c r=\"ZZZZZZZZZZZZZZZZZZ1\"><v>1</v></c>", "<c r=\"1\"><v>1</v></c>", "<c t=\"s\"><v>5</v></c>", "<c><v>abc</v></c>"] {
            #expect(throws: CodedError(.inputDamaged)) { try read(fixture, sheet("<row>\(cell)</row>"), .xlsx) }
        }
        #expect(throws: CodedError(.inputDamaged)) { try read(fixture, sheet("<row r=\"99999999999\"><c><v>1</v></c></row>"), .xlsx) }
        let formula = try read(fixture, sheet("<row><c><f>1+1</f><v>2</v></c></row>"), .xlsx)
        #expect(formula.sheets[0].rows == [[.number(2, .general)]] && formula.notices == [.cellsSimplified])

        var zip = ZipWriter()
        try zip.add("mimetype", Data(OdsFile.kind.utf8), isStored: true)
        try zip.add("content.xml", "<d xmlns:o=\"o\" xmlns:t=\"t\"><o:body><o:spreadsheet><t:table><t:table-row t:number-rows-repeated=\"1000000\"><t:table-cell t:number-columns-repeated=\"1000\" o:value-type=\"float\" o:value=\"1\"/></t:table-row></t:table></o:spreadsheet></o:body></d>")
        #expect(throws: CodedError(.inputTooLarge)) { try read(fixture, zip.finish(), .ods) }
    }

    @Test func tablesArePrintedCompletely() async throws {
        let fixture = try Fixture()
        // Too many columns for one page, too many rows for one page, and one text longer than a page.
        var rows = (1...80).map { row in (1...30).map { Cell.text("r\(row)c\($0)") } }
        rows[4][2] = .text((1...900).map { "word\($0)" }.joined(separator: " "))
        let book = Workbook(sheets: [Sheet(name: "Wide", rows: rows), Sheet(name: "Other", rows: [[.text("single")]])])
        let conversion = try await convert(fixture, XlsxFile.write(book), .xlsx, .pdf)
        let document = try #require(PDFDocument(url: conversion.outputs[0]))
        let text = try #require(document.string)
        for part in ["r1c1", "r80c30", "r5c4", "word1 ", "word900", "Wide", "Other", "single"] { #expect(text.contains(part), "\(part)") }
        #expect(document.page(at: 0)?.bounds(for: .mediaBox).width == 842)
        #expect(document.page(at: document.pageCount - 1)?.bounds(for: .mediaBox).width == 595)
    }

    /// Files that Apple ships with its own programs, when they are installed.
    @Test func readsRealFiles() throws {
        let fixture = try Fixture()
        for (path, format) in [("/Applications/Numbers.app/Contents/Resources/BlankDelimited.xls", FileFormat.xls),
                               ("/Applications/Numbers.app/Contents/Resources/FontTemplate.xlsx", .xlsx)] where FileManager.default.fileExists(atPath: path) {
            let book = try read(fixture, Data(contentsOf: URL(filePath: path)), format)
            #expect(!book.sheets.isEmpty)
        }
    }
}

@Suite struct SubtitleTests {
    private func convert(_ text: String, _ from: FileFormat, _ to: FileFormat) async throws -> (text: String, notices: [ConversionNotice]) {
        let fixture = try Fixture()
        try Data(text.utf8).write(to: fixture.input)
        try TypeValidation.validate(FileHandle(forReadingFrom: fixture.input), declared: from)
        let job = fixture.job(to, from: from)
        let conversion = try await SubtitleConverter().convert(job)
        try await SubtitleConverter().verify(conversion, for: job)
        return (try String(contentsOf: conversion.outputs[0], encoding: .utf8), conversion.notices)
    }

    @Test func bothWaysKeepTimesAndStyles() async throws {
        let srt = "1\n00:00:01,000 --> 00:00:02,500\nMerhaba <i>dünya</i>\nI <3 you & me\n\n2\n01:02:03,004 --> 01:02:04,000\nEnd\n\n"
        let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nMerhaba <i>dünya</i>\nI &lt;3 you &amp; me\n\n01:02:03.004 --> 01:02:04.000\nEnd\n\n"
        let there = try await convert("\u{FEFF}" + srt.replacing("\n", with: "\r\n"), .srt, .vtt)
        #expect(there.text == vtt && there.notices.isEmpty)
        let back = try await convert(vtt, .vtt, .srt)
        #expect(back.text == srt && back.notices.isEmpty)
    }

    @Test func lostPartsAreReported() async throws {
        let vtt = "WEBVTT - title\n\nNOTE a comment\n\nSTYLE\n::cue { color: red }\n\nname\n00:01.000 --> 00:02.000 align:start\n<v Ece><c.big>Hi</c></v>\n"
        let result = try await convert(vtt, .vtt, .srt)
        #expect(result.text == "1\n00:00:01,000 --> 00:00:02,000\nHi\n\n" && result.notices == [.contentDropped])
        let srt = try await convert("1\n0:00:01,5 --> 0:00:02,0\n{\\an8}<font color=\"red\">Up</font>\n2\n00:00:03,000 --> 00:00:04,000\nNext\n", .srt, .vtt)
        #expect(srt.text.contains("00:00:01.500 --> 00:00:02.000\nUp\n\n00:00:03.000") && srt.notices == [.contentDropped])
    }

    @Test func otherTextsAreRefused() async throws {
        await #expect(throws: CodedError(.inputTypeMismatch)) { try await convert("Hello\n", .vtt, .srt) }
        await #expect(throws: CodedError(.inputNoText)) { try await convert("Hello --> there\n", .srt, .vtt) }
    }
}
