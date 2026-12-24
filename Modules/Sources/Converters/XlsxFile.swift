import FileSecurity
import Foundation
import Observability

enum XlsxFile {
    private static let office = "http://schemas.openxmlformats.org"
    /// Formats that a written file uses. Anything else in a source gets lost.
    private static let formats: [(style: CellStyle, number: Int)] = [(.general, 0), (.date, 14), (.time, 21), (.dateTime, 22), (.percent, 10)]

    private struct Look {
        let style: CellStyle
        let isPlain: Bool
    }

    static func read(_ url: URL, limits: Limits) throws -> Workbook {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let archive = try ZipArchive(handle, limits: limits)
        guard let main = try archive.read("xl/workbook.xml") else { throw CodedError(.inputDamaged) }
        let book = try XMLTree.parse(main)
        var targets: [String: String] = [:]
        if let data = try archive.read("xl/_rels/workbook.xml.rels") {
            for node in try XMLTree.parse(data).all("Relationship") {
                guard let id = node.attributes["Id"], let target = node.attributes["Target"], node.attributes["Type"]?.hasSuffix("/worksheet") == true
                else { continue }
                targets[id] = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
            }
        }
        let strings = try archive.read("xl/sharedStrings.xml").map { try XMLTree.parse($0).all("si").map(text) } ?? []
        let looks = try archive.read("xl/styles.xml").map { Self.looks(try XMLTree.parse($0)) } ?? []
        let startsIn1904 = ["1", "true"].contains(book.first("workbookPr")?.attributes["date1904"] ?? "")

        var result = Workbook()
        var (seen, free): (Set<String>, Int) = ([], limits.tableCells)
        var (isSimplified, hasDropped) = (false, false)
        for sheet in book.first("sheets")?.all("sheet") ?? [] {
            guard let id = sheet.attributes["id"], let target = targets[id], let data = try archive.read(target) else {
                hasDropped = true
                continue
            }
            guard seen.insert(target).inserted else { throw CodedError(.inputArchiveUnsafe) }
            let root = try XMLTree.parse(data)
            if root.first("mergeCells") != nil { isSimplified = true }
            var grid = SheetGrid(limit: free)
            var row = -1
            for line in root.first("sheetData")?.all("row") ?? [] {
                try Task.checkCancellation()
                row = line.attributes["r"].flatMap(Int.init).map { $0 - 1 } ?? row + 1
                var column = -1
                for cell in line.children where cell.name == "c" {
                    column = try cell.attributes["r"].map(Self.column) ?? column + 1
                    let look = cell.attributes["s"].flatMap(Int.init).flatMap { looks.indices.contains($0) ? looks[$0] : nil }
                    if cell.first("f") != nil || look?.isPlain == false { isSimplified = true }
                    try grid.set(row, column, value(cell, look?.style ?? .general, strings, startsIn1904))
                }
            }
            free = grid.free
            result.sheets.append(Sheet(name: sheet.attributes["name"] ?? "Sheet\(result.sheets.count + 1)", rows: grid.rows))
        }
        let images = archive.names.count { $0.hasPrefix("xl/media/") }
        if images > 0 { result.notices.append(.imagesDropped(images)) }
        if hasDropped || archive.names.contains(where: { $0.hasPrefix("xl/charts/") || $0.hasPrefix("xl/comments") || $0.hasSuffix("vbaProject.bin") }) {
            result.notices.append(.contentDropped)
        }
        if isSimplified { result.notices.append(.cellsSimplified) }
        return result
    }

    private static func value(_ cell: XMLNode, _ style: CellStyle, _ strings: [String], _ startsIn1904: Bool) throws -> Cell {
        let value = cell.first("v")?.text ?? ""
        switch cell.attributes["t"] ?? "n" {
        case "s":
            guard !value.isEmpty else { return .empty }
            guard let index = Int(value), strings.indices.contains(index) else { throw CodedError(.inputDamaged) }
            return .clean(strings[index])
        case "inlineStr": return .clean(cell.first("is").map(text) ?? "")
        case "b": return value.isEmpty ? .empty : .flag(value == "1")
        case "d": return CellDate.serial(value).map { .number($0.value, $0.style) } ?? .clean(value)
        case "n":
            guard !value.isEmpty else { return .empty }
            guard let number = Double(value), number.isFinite else { throw CodedError(.inputDamaged) }
            let isDate = style != .general && style != .percent
            return .number(number + (startsIn1904 && isDate && style != .time ? 1_462 : 0), style)
        default: return .clean(value)
        }
    }

    /// Without the reading aids for Japanese.
    private static func text(_ node: XMLNode) -> String {
        node.children.map { $0.name == "t" ? $0.text : $0.name == "r" ? $0.first("t")?.text ?? "" : "" }.joined()
            .replacing("_x000D_", with: "")
    }

    private static func looks(_ styles: XMLNode) -> [Look] {
        var custom: [Int: String] = [:]
        for node in styles.first("numFmts")?.all("numFmt") ?? [] {
            if let id = node.attributes["numFmtId"].flatMap(Int.init) { custom[id] = node.attributes["formatCode"] }
        }
        return (styles.first("cellXfs")?.all("xf") ?? []).map { node in
            func number(_ name: String) -> Int { node.attributes[name].flatMap(Int.init) ?? 0 }
            let format = number("numFmtId")
            let isPlain = number("fontId") == 0 && number("fillId") == 0 && number("borderId") == 0 && formats.contains { $0.number == format }
            return Look(style: custom[format].map(CellDate.style) ?? CellDate.style(number: format) ?? .general, isPlain: isPlain)
        }
    }

    private static func column(_ reference: String) throws -> Int {
        var column = 0
        for byte in reference.utf8 {
            guard (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) else { break }
            column = column * 26 + Int(byte - 64)
            guard column <= SheetGrid.maximumColumns else { throw CodedError(.inputDamaged) }
        }
        guard column > 0 else { throw CodedError(.inputDamaged) }
        return column - 1
    }

    static func name(_ column: Int) -> String {
        var (rest, name) = (column + 1, "")
        while rest > 0 {
            name = String(UnicodeScalar(UInt8(65 + (rest - 1) % 26))) + name
            rest = (rest - 1) / 26
        }
        return name
    }

    static func write(_ book: Workbook) throws -> Data {
        let relation = "\(office)/officeDocument/2006/relationships"
        let space = "xmlns=\"\(office)/spreadsheetml/2006/main\""
        let kind = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        let names = sheetNames(book.sheets.map(\.name))
        var zip = ZipWriter()
        let numbers = 1...max(1, book.sheets.count)
        try zip.add("[Content_Types].xml", XMLTree.header + "<Types xmlns=\"\(office)/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"\(kind).sheet.main+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"\(kind).styles+xml\"/>"
            + numbers.map { "<Override PartName=\"/xl/worksheets/sheet\($0).xml\" ContentType=\"\(kind).worksheet+xml\"/>" }.joined() + "</Types>")
        func relations(_ content: String) -> String {
            XMLTree.header + "<Relationships xmlns=\"\(office)/package/2006/relationships\">\(content)</Relationships>"
        }
        try zip.add("_rels/.rels", relations("<Relationship Id=\"main\" Type=\"\(relation)/officeDocument\" Target=\"xl/workbook.xml\"/>"))
        try zip.add("xl/_rels/workbook.xml.rels", relations(
            numbers.map { "<Relationship Id=\"sheet\($0)\" Type=\"\(relation)/worksheet\" Target=\"worksheets/sheet\($0).xml\"/>" }.joined()
                + "<Relationship Id=\"styles\" Type=\"\(relation)/styles\" Target=\"styles.xml\"/>"))
        try zip.add("xl/workbook.xml", XMLTree.header + "<workbook \(space) xmlns:r=\"\(relation)\"><sheets>"
            + names.enumerated().map { "<sheet name=\"\(XMLTree.escape($0.element))\" sheetId=\"\($0.offset + 1)\" r:id=\"sheet\($0.offset + 1)\"/>" }.joined()
            + "</sheets></workbook>")
        try zip.add("xl/styles.xml", XMLTree.header + "<styleSheet \(space)><fonts count=\"1\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs><cellXfs count=\"\(formats.count)\">"
            + formats.map { "<xf numFmtId=\"\($0.number)\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyNumberFormat=\"1\"/>" }.joined()
            + "</cellXfs></styleSheet>")
        for (index, sheet) in book.sheets.enumerated() { try zip.add("xl/worksheets/sheet\(index + 1).xml", content(sheet, space)) }
        return zip.finish()
    }

    private static func content(_ sheet: Sheet, _ space: String) throws -> String {
        guard sheet.rows.count <= SheetGrid.maximumRows else { throw CodedError(.outputTooLarge) }
        var result = XMLTree.header + "<worksheet \(space)><sheetData>"
        for (index, row) in sheet.rows.enumerated() where !row.isEmpty {
            if index % 1_000 == 0 { try Task.checkCancellation() }
            result += "<row r=\"\(index + 1)\">"
            for (column, cell) in row.enumerated() where cell != .empty {
                let place = "r=\"\(name(column))\(index + 1)\""
                switch cell {
                case .empty: continue
                case .text(let text):
                    guard text.utf16.count <= 32_767 else { throw CodedError(.outputTooLarge) }
                    result += "<c \(place) t=\"inlineStr\"><is><t xml:space=\"preserve\">\(XMLTree.escape(text))</t></is></c>"
                case .flag(let isOn): result += "<c \(place) t=\"b\"><v>\(isOn ? 1 : 0)</v></c>"
                case .number(let value, let style):
                    let look = formats.firstIndex { $0.style == style } ?? 0
                    result += "<c \(place) s=\"\(look)\"><v>\(value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : "\(value)")</v></c>"
                }
            }
            result += "</row>"
        }
        return result + "</sheetData></worksheet>"
    }

    /// At most 31 characters, none of []:*?/\ and no name twice, or the file would be refused.
    static func sheetNames(_ names: [String]) -> [String] {
        var used: Set<String> = []
        return names.map { name in
            var clean = String(PlainText.clean(name).map { "[]:*?/\\\n\t".contains($0) ? " " : $0 })
                .trimmingCharacters(in: CharacterSet(charactersIn: " '"))
            while clean.utf16.count > 31 { clean.removeLast() }
            if clean.isEmpty { clean = "Sheet" }
            var (result, number) = (clean, 2)
            while !used.insert(result.lowercased()).inserted {
                let end = " \(number)"
                var start = clean
                while start.utf16.count + end.utf16.count > 31 { start.removeLast() }
                (result, number) = (start + end, number + 1)
            }
            return result
        }
    }
}
