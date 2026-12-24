import FileSecurity
import Foundation
import Observability

enum OdsFile {
    static let kind = "application/vnd.oasis.opendocument.spreadsheet"

    static func read(_ url: URL, limits: Limits) throws -> Workbook {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let archive = try ZipArchive(handle, limits: limits)
        if let manifest = try archive.read("META-INF/manifest.xml"), manifest.range(of: Data("encryption-data".utf8)) != nil {
            throw CodedError(.inputProtected)
        }
        guard let data = try archive.read("content.xml") else { throw CodedError(.inputDamaged) }
        let root = try XMLTree.parse(data, keepsText: true)
        guard let body = root.first("body")?.first("spreadsheet") else { throw CodedError(.inputDamaged) }
        var isSimplified = root.first("automatic-styles")?.all("style").contains {
            $0.attributes["family"] == "table-cell" && $0.contains(["text-properties", "table-cell-properties", "paragraph-properties"])
        } ?? false
        var (images, hasDropped) = (0, false)
        var result = Workbook()
        var free = limits.tableCells
        for table in body.all("table") {
            var grid = SheetGrid(limit: free)
            var row = 0
            func walk(_ node: XMLNode) throws {
                for child in node.children {
                    switch child.name {
                    case "table-row": try add(child)
                    case "table-row-group", "table-header-rows", "table-rows": try walk(child)
                    case "shapes":
                        images += child.count("image")
                        hasDropped = true
                    default: continue
                    }
                }
            }
            func add(_ line: XMLNode) throws {
                try Task.checkCancellation()
                var cells: [(column: Int, count: Int, cell: Cell)] = []
                var column = 0
                for child in line.children where child.name == "table-cell" || child.name == "covered-table-cell" {
                    if child.attributes["formula"] != nil || child.attributes["value-type"] == "currency"
                        || child.attributes["number-columns-spanned"] ?? "1" != "1" { isSimplified = true }
                    images += child.count("image")
                    if child.contains(["annotation", "object"]) { hasDropped = true }
                    let count = Self.repeats(child, "number-columns-repeated")
                    let cell = Self.value(child)
                    if cell != .empty { cells.append((column, count, cell)) }
                    column += count
                }
                let count = Self.repeats(line, "number-rows-repeated")
                if !cells.isEmpty {
                    for number in 0..<count {
                        for entry in cells {
                            for offset in 0..<entry.count { try grid.set(row + number, entry.column + offset, entry.cell) }
                        }
                    }
                }
                row += count
            }
            try walk(table)
            free = grid.free
            result.sheets.append(Sheet(name: table.attributes["name"] ?? "Sheet\(result.sheets.count + 1)", rows: grid.rows))
        }
        if images > 0 { result.notices.append(.imagesDropped(images)) }
        if hasDropped { result.notices.append(.contentDropped) }
        if isSimplified { result.notices.append(.cellsSimplified) }
        return result
    }

    private static func repeats(_ node: XMLNode, _ name: String) -> Int {
        min(max(node.attributes[name].flatMap(Int.init) ?? 1, 1), 10_000_000)
    }

    private static func value(_ node: XMLNode) -> Cell {
        let number = node.attributes["value"].flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
        switch node.attributes["value-type"] {
        case "float", "currency": if let number { return .number(number, .general) }
        case "percentage": if let number { return .number(number, .percent) }
        case "boolean": return .flag(node.attributes["boolean-value"] == "true")
        case "date": if let date = node.attributes["date-value"].flatMap(CellDate.serial) { return .number(date.value, date.style) }
        case "time": if let time = node.attributes["time-value"].flatMap(CellDate.duration) { return .number(time, .time) }
        default: break
        }
        let lines = node.all("p").map(text)
        return .clean(lines.isEmpty ? node.attributes["string-value"] ?? "" : lines.joined(separator: "\n"))
    }

    private static func text(_ node: XMLNode) -> String {
        node.children.map { child in
            switch child.name {
            case XMLNode.textName: child.text
            case "s": String(repeating: " ", count: min(max(child.attributes["c"].flatMap(Int.init) ?? 1, 0), 1_000))
            case "tab": "\t"
            case "line-break": "\n"
            case "annotation", "note": ""
            default: text(child)
            }
        }.joined()
    }

    static func write(_ book: Workbook) throws -> Data {
        let spaces = ["office": "office", "table": "table", "text": "text", "style": "style", "number": "datastyle"].sorted { $0.key < $1.key }
            .map { "xmlns:\($0.key)=\"urn:oasis:names:tc:opendocument:xmlns:\($0.value):1.0\"" }.joined(separator: " ")
        let day = "<number:year number:style=\"long\"/><number:text>-</number:text><number:month number:style=\"long\"/><number:text>-</number:text><number:day number:style=\"long\"/>"
        let clock = "<number:hours number:style=\"long\"/><number:text>:</number:text><number:minutes number:style=\"long\"/><number:text>:</number:text><number:seconds number:style=\"long\"/>"
        var content = XMLTree.header + "<office:document-content \(spaces) office:version=\"1.2\"><office:automatic-styles>"
            + "<number:date-style style:name=\"N1\">\(day)</number:date-style><number:time-style style:name=\"N2\">\(clock)</number:time-style>"
            + "<number:date-style style:name=\"N3\">\(day)<number:text> </number:text>\(clock)</number:date-style>"
            + "<number:percentage-style style:name=\"N4\"><number:number number:decimal-places=\"2\" number:min-integer-digits=\"1\"/><number:text>%</number:text></number:percentage-style>"
            + (1...4).map { "<style:style style:name=\"c\($0)\" style:family=\"table-cell\" style:data-style-name=\"N\($0)\"/>" }.joined()
            + "</office:automatic-styles><office:body><office:spreadsheet>"
        for (name, sheet) in zip(XlsxFile.sheetNames(book.sheets.map(\.name)), book.sheets) {
            guard sheet.rows.count <= SheetGrid.maximumRows else { throw CodedError(.outputTooLarge) }
            content += "<table:table table:name=\"\(XMLTree.escape(name))\">"
            for (index, row) in sheet.rows.enumerated() {
                if index % 1_000 == 0 { try Task.checkCancellation() }
                content += "<table:table-row>" + (row.isEmpty ? "<table:table-cell/>" : row.map(cell).joined()) + "</table:table-row>"
            }
            content += (sheet.rows.isEmpty ? "<table:table-row><table:table-cell/></table:table-row>" : "") + "</table:table>"
        }
        content += "</office:spreadsheet></office:body></office:document-content>"
        var zip = ZipWriter()
        // Has to be the first entry and readable without unpacking.
        try zip.add("mimetype", Data(kind.utf8), isStored: true)
        try zip.add("content.xml", content)
        try zip.add("META-INF/manifest.xml", XMLTree.header + "<manifest:manifest xmlns:manifest=\"urn:oasis:names:tc:opendocument:xmlns:manifest:1.0\" manifest:version=\"1.2\"><manifest:file-entry manifest:full-path=\"/\" manifest:media-type=\"\(kind)\"/><manifest:file-entry manifest:full-path=\"content.xml\" manifest:media-type=\"text/xml\"/></manifest:manifest>")
        return zip.finish()
    }

    private static func cell(_ cell: Cell) -> String {
        func write(_ kind: String, _ value: String, _ style: Int? = nil) -> String {
            "<table:table-cell\(style.map { " table:style-name=\"c\($0)\"" } ?? "") office:value-type=\"\(kind)\" \(value)>\(paragraphs(cell.plainText))</table:table-cell>"
        }
        switch cell {
        case .empty: return "<table:table-cell/>"
        case .text(let text): return "<table:table-cell office:value-type=\"string\">\(paragraphs(text))</table:table-cell>"
        case .flag(let isOn): return write("boolean", "office:boolean-value=\"\(isOn)\"")
        case .number(let value, let style):
            let plain = "office:value=\"\(value)\""
            guard style != .general else { return write("float", plain) }
            guard style != .percent else { return write("percentage", plain, 4) }
            guard let text = CellDate.text(value, style) else { return write("float", plain) }
            if style == .time {
                let parts = text.split(separator: ":")
                return write("time", "office:time-value=\"PT\(parts[0])H\(parts[1])M\(parts[2])S\"", 2)
            }
            return write("date", "office:date-value=\"\(text.replacing(" ", with: "T"))\"", style == .date ? 1 : 3)
        }
    }

    private static func paragraphs(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            var (result, spaces) = ("", 0)
            func flush() {
                // One space between words is kept, more of them have to be counted.
                if spaces == 1, !result.isEmpty { result += " " } else if spaces > 0 { result += "<text:s text:c=\"\(spaces)\"/>" }
                spaces = 0
            }
            for character in line {
                if character == " " { spaces += 1; continue }
                flush()
                result += character == "\t" ? "<text:tab/>" : XMLTree.escape(String(character))
            }
            if spaces > 0 { result += "<text:s text:c=\"\(spaces)\"/>" }
            return "<text:p>\(result)</text:p>"
        }.joined()
    }
}
