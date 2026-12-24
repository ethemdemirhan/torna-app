import Compression
import FileSecurity
import Foundation
import Observability

enum DocxWriter {
    private static let office = "http://schemas.openxmlformats.org"
    private static let header = XMLTree.header

    static func write(_ document: Document) throws -> Data {
        var body = ""
        var links: [String] = []
        // Every ordered list gets its own number, otherwise the second list would continue the first.
        var starts: [Int] = []
        var isInOrderedList = false

        func runs(_ spans: [Span]) -> String {
            spans.merged.map { span in
                var style = ""
                if span.isCode { style += "<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/>" }
                if span.isBold { style += "<w:b/>" }
                if span.isItalic { style += "<w:i/>" }
                if span.link != nil { style += "<w:color w:val=\"0563C1\"/><w:u w:val=\"single\"/>" }
                let pieces = span.text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                    line.split(separator: "\t", omittingEmptySubsequences: false)
                        .map { $0.isEmpty ? "" : "<w:t xml:space=\"preserve\">\(XMLTree.escape(String($0)))</w:t>" }
                        .joined(separator: "<w:tab/>")
                }
                let run = "<w:r><w:rPr>\(style)</w:rPr>\(pieces.joined(separator: "<w:br/>"))</w:r>"
                guard let link = Span.safeLink(span.link) else { return run }
                links.append(link)
                return "<w:hyperlink r:id=\"link\(links.count)\">\(run)</w:hyperlink>"
            }.joined()
        }
        func paragraph(_ properties: String, _ spans: [Span]) -> String {
            "<w:p><w:pPr>\(properties)</w:pPr>\(runs(spans))</w:p>"
        }

        for block in document.blocks {
            try Task.checkCancellation()
            var isOrdered = false
            switch block {
            case .heading(let level, let spans):
                body += paragraph("<w:pStyle w:val=\"Heading\(min(max(level, 1), 6))\"/>", spans)
            case .paragraph(let spans): body += paragraph("", spans)
            case .quote(let spans): body += paragraph("<w:pStyle w:val=\"Quote\"/>", spans)
            case .code(let text): body += paragraph("<w:pStyle w:val=\"Code\"/>", [Span(text: text, isCode: true)])
            case .rule:
                body += "<w:p><w:pPr><w:pBdr><w:bottom w:val=\"single\" w:sz=\"6\" w:space=\"1\" w:color=\"auto\"/></w:pBdr></w:pPr></w:p>"
            case .listItem(let level, let number, let spans):
                isOrdered = number != nil || isInOrderedList && level > 0
                if let number, !isInOrderedList { starts.append(level == 0 ? max(number, 0) : 1) }
                let list = number == nil ? 1 : starts.count + 1
                body += paragraph(
                    "<w:numPr><w:ilvl w:val=\"\(min(max(level, 0), 8))\"/><w:numId w:val=\"\(list)\"/></w:numPr>", spans)
            case .table(let rows):
                let columns = max(1, rows.map(\.count).max() ?? 1)
                body += "<w:tbl><w:tblPr><w:tblStyle w:val=\"Grid\"/><w:tblW w:w=\"5000\" w:type=\"pct\"/></w:tblPr><w:tblGrid>"
                    + String(repeating: "<w:gridCol w:w=\"\(9_000 / columns)\"/>", count: columns) + "</w:tblGrid>"
                for row in rows {
                    let cells = (0..<columns).map { index in
                        "<w:tc><w:tcPr><w:tcW w:w=\"\(9_000 / columns)\" w:type=\"dxa\"/></w:tcPr>"
                            + paragraph("", index < row.count ? row[index] : []) + "</w:tc>"
                    }
                    body += "<w:tr>\(cells.joined())</w:tr>"
                }
                // Word needs a paragraph after a table.
                body += "</w:tbl><w:p/>"
            }
            isInOrderedList = isOrdered
        }

        let main = header + "<w:document xmlns:w=\"\(office)/wordprocessingml/2006/main\" xmlns:r=\"\(office)/officeDocument/2006/relationships\"><w:body>\(body)<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgMar w:top=\"1134\" w:right=\"1134\" w:bottom=\"1134\" w:left=\"1134\" w:header=\"709\" w:footer=\"709\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>"
        let relations = links.enumerated().map {
            "<Relationship Id=\"link\($0.offset + 1)\" Type=\"\(office)/officeDocument/2006/relationships/hyperlink\" Target=\"\(XMLTree.escape($0.element))\" TargetMode=\"External\"/>"
        }.joined()
        var zip = ZipWriter()
        try zip.add("[Content_Types].xml", contentTypes)
        try zip.add("_rels/.rels", relationships(
            "<Relationship Id=\"main\" Type=\"\(office)/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/>"))
        try zip.add("word/document.xml", main)
        try zip.add("word/_rels/document.xml.rels", relationships(
            "<Relationship Id=\"styles\" Type=\"\(office)/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/><Relationship Id=\"numbering\" Type=\"\(office)/officeDocument/2006/relationships/numbering\" Target=\"numbering.xml\"/>\(relations)"))
        try zip.add("word/styles.xml", styles)
        try zip.add("word/numbering.xml", numbering(starts))
        return zip.finish()
    }

    private static func relationships(_ content: String) -> String {
        header + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(content)</Relationships>"
    }

    private static var contentTypes: String {
        let word = "application/vnd.openxmlformats-officedocument.wordprocessingml"
        return header + "<Types xmlns=\"\(office)/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/word/document.xml\" ContentType=\"\(word).document.main+xml\"/><Override PartName=\"/word/styles.xml\" ContentType=\"\(word).styles+xml\"/><Override PartName=\"/word/numbering.xml\" ContentType=\"\(word).numbering+xml\"/></Types>"
    }

    private static var styles: String {
        let headings = (1...6).map { level in
            let size = [32, 28, 26, 24, 22, 22][level - 1]
            return "<w:style w:type=\"paragraph\" w:styleId=\"Heading\(level)\"><w:name w:val=\"heading \(level)\"/><w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:pPr><w:keepNext/><w:spacing w:before=\"240\" w:after=\"80\"/><w:outlineLvl w:val=\"\(level - 1)\"/></w:pPr><w:rPr><w:b/><w:sz w:val=\"\(size)\"/></w:rPr></w:style>"
        }.joined()
        let borders = ["top", "left", "bottom", "right", "insideH", "insideV"].map {
            "<w:\($0) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        }.joined()
        return header + "<w:styles xmlns:w=\"\(office)/wordprocessingml/2006/main\"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii=\"Helvetica\" w:hAnsi=\"Helvetica\" w:cs=\"Helvetica\"/><w:sz w:val=\"22\"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after=\"120\"/></w:pPr></w:pPrDefault></w:docDefaults><w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/></w:style>\(headings)<w:style w:type=\"paragraph\" w:styleId=\"Quote\"><w:name w:val=\"Quote\"/><w:basedOn w:val=\"Normal\"/><w:pPr><w:ind w:left=\"567\"/></w:pPr><w:rPr><w:i/></w:rPr></w:style><w:style w:type=\"paragraph\" w:styleId=\"Code\"><w:name w:val=\"Code\"/><w:basedOn w:val=\"Normal\"/><w:rPr><w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/><w:sz w:val=\"18\"/></w:rPr></w:style><w:style w:type=\"table\" w:styleId=\"Grid\"><w:name w:val=\"Table Grid\"/><w:tblPr><w:tblBorders>\(borders)</w:tblBorders></w:tblPr></w:style></w:styles>"
    }

    private static func numbering(_ starts: [Int]) -> String {
        func levels(_ format: String, _ text: (Int) -> String) -> String {
            (0...8).map { level in
                "<w:lvl w:ilvl=\"\(level)\"><w:start w:val=\"1\"/><w:numFmt w:val=\"\(format)\"/><w:lvlText w:val=\"\(text(level))\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"\(720 * (level + 1))\" w:hanging=\"360\"/></w:pPr></w:lvl>"
            }.joined()
        }
        let ordered = starts.enumerated().map {
            "<w:num w:numId=\"\($0.offset + 2)\"><w:abstractNumId w:val=\"1\"/><w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"\($0.element)\"/></w:lvlOverride></w:num>"
        }.joined()
        return header + "<w:numbering xmlns:w=\"\(office)/wordprocessingml/2006/main\"><w:abstractNum w:abstractNumId=\"0\">\(levels("bullet") { _ in "•" })</w:abstractNum><w:abstractNum w:abstractNumId=\"1\">\(levels("decimal") { "%\($0 + 1)." })</w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num>\(ordered)</w:numbering>"
    }
}

/// Writes a ZIP file in memory. Dates are fixed, so equal input gives equal output.
struct ZipWriter {
    private var data = Data()
    private var directory = Data()
    private var count = 0

    mutating func add(_ name: String, _ text: String) throws { try add(name, Data(text.utf8)) }

    mutating func add(_ name: String, _ content: Data, isStored: Bool = false) throws {
        var packed = isStored ? content : Data()
        if !isStored { do {
            let filter = try OutputFilter(.compress, using: .zlib) { if let chunk = $0 { packed.append(chunk) } }
            try filter.write(content)
            try filter.finalize()
        } catch { throw CodedError(.conversionFailed) } }
        let offset = data.count
        guard offset + packed.count < Int(Int32.max), content.count < Int(Int32.max)
        else { throw CodedError(.outputTooLarge) }
        // Version, flags (names are UTF-8), method, time, date (1 January 1980), checksum, sizes, name length.
        let shared = numbers((20, 2), (0x800, 2), (isStored ? 0 : 8, 2), (0, 2), (0x21, 2), (Int(Checksum.crc32(content)), 4),
                             (packed.count, 4), (content.count, 4), (name.utf8.count, 2), (0, 2))
        data += numbers((0x0403_4B50, 4))
        data += shared
        data += Data(name.utf8)
        data += packed
        directory += numbers((0x0201_4B50, 4), (20, 2))
        directory += shared
        directory += numbers((0, 2), (0, 2), (0, 2), (0, 4), (offset, 4))
        directory += Data(name.utf8)
        count += 1
    }

    func finish() -> Data {
        data + directory + numbers((0x0605_4B50, 4), (0, 4), (count, 2), (count, 2), (directory.count, 4), (data.count, 4), (0, 2))
    }

    /// Numbers with their lengths in bytes. One long sum of them takes the compiler many seconds.
    private func numbers(_ fields: (Int, Int)...) -> Data {
        fields.reduce(into: Data()) { data, field in
            data += (0..<field.1).map { UInt8(truncatingIfNeeded: field.0 >> (8 * $0)) }
        }
    }
}
