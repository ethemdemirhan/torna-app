import FileSecurity
import Foundation
import Observability

/// Titles, texts and tables of PowerPoint slides, in the order of the presentation.
struct PptxReader {
    private let archive: ZipArchive
    private var links: [String: String] = [:]
    private var images = 0
    private var hasDropped = false
    private var blocks: [Block] = []

    static func read(_ url: URL, limits: Limits) throws -> Document {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        var reader = PptxReader(archive: try ZipArchive(handle, limits: limits))
        guard let data = try reader.archive.read("ppt/presentation.xml") else { throw CodedError(.inputDamaged) }
        let targets = try reader.relations("ppt/_rels/presentation.xml.rels")
        var seen: Set<String> = []
        for slide in try XMLTree.parse(data).first("sldIdLst")?.all("sldId") ?? [] {
            try Task.checkCancellation()
            guard let target = slide.relation.flatMap({ targets[$0] }) else { throw CodedError(.inputDamaged) }
            guard seen.insert(target).inserted else { throw CodedError(.inputArchiveUnsafe) }
            try reader.slide(target.hasPrefix("/") ? String(target.dropFirst()) : "ppt/" + target)
        }
        var notices: [ConversionNotice] = [.layoutSimplified]
        if reader.images > 0 { notices.append(.imagesDropped(reader.images)) }
        if reader.hasDropped || reader.archive.names.contains(where: { $0.hasPrefix("ppt/notesSlides/") || $0.hasPrefix("ppt/comments") }) {
            notices.append(.contentDropped)
        }
        return Document(blocks: reader.blocks, notices: notices)
    }

    private init(archive: ZipArchive) { self.archive = archive }

    private func relations(_ path: String) throws -> [String: String] {
        guard let data = try archive.read(path) else { return [:] }
        return try XMLTree.parse(data).all("Relationship").reduce(into: [:]) { result, node in
            if let id = node.attributes["Id"], let target = node.attributes["Target"] { result[id] = target }
        }
    }

    private mutating func slide(_ path: String) throws {
        guard let data = try archive.read(path) else { throw CodedError(.inputDamaged) }
        let root = try XMLTree.parse(data)
        // The author does not show this slide.
        if ["0", "false"].contains(root.attributes["show"] ?? "") { hasDropped = true; return }
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        links = try relations("ppt/slides/_rels/\(name).rels")
        let start = blocks.count
        if let tree = root.first("cSld")?.first("spTree") { shapes(tree) }
        // A title first, even when another shape lies below it.
        if let title = blocks[start...].firstIndex(where: { if case .heading = $0 { true } else { false } }) {
            blocks.insert(blocks.remove(at: title), at: start)
        } else if start > 0, blocks.count > start { blocks.insert(.rule, at: start) }
    }

    private mutating func shapes(_ parent: XMLNode) {
        for node in parent.children {
            switch node.name {
            case "grpSp": shapes(node)
            case "AlternateContent": if let choice = node.first("Choice") ?? node.first("Fallback") { shapes(choice) }
            case "pic": images += 1
            case "sp":
                let place = node.first("nvSpPr")?.first("nvPr")?.first("ph")
                let kind = place.map { $0.attributes["type"] ?? "body" }
                // Numbers, dates and footers repeat on every slide.
                guard !["sldNum", "dt", "ftr", "hdr"].contains(kind ?? "") else { continue }
                if let body = node.first("txBody") { text(body, kind) }
            case "graphicFrame":
                guard let table = node.first("graphic")?.first("graphicData")?.first("tbl") else { hasDropped = true; continue }
                blocks.append(.table(table.all("tr").map { row in
                    row.all("tc").map { cell in
                        cell.first("txBody")?.all("p").map(spans).reduce(into: []) { result, line in
                            if !result.isEmpty { result.append(Span(text: "\n")) }
                            result += line
                        }.merged ?? []
                    }
                }))
            default: continue
            }
        }
    }

    private mutating func text(_ body: XMLNode, _ kind: String?) {
        let lines = body.all("p").map { (node: $0, spans: spans($0).trimmed) }.filter { !$0.spans.isEmpty }
        if kind == "title" || kind == "ctrTitle" {
            let title = lines.map(\.spans).reduce(into: [Span]()) { result, line in
                if !result.isEmpty { result.append(Span(text: " ")) }
                result += line
            }
            if !title.isEmpty { blocks.append(.heading(level: 1, title.merged)) }
            return
        }
        for (node, spans) in lines {
            let properties = node.first("pPr")
            let level = min(max(properties?.attributes["lvl"].flatMap(Int.init) ?? 0, 0), 8)
            let hasMark = properties?.first("buChar") != nil || properties?.first("buAutoNum") != nil
            let isItem = hasMark || kind == "body" && lines.count > 1 && properties?.first("buNone") == nil
            blocks.append(isItem ? .listItem(level: level, number: nil, spans) : .paragraph(spans))
        }
    }

    private func spans(_ paragraph: XMLNode) -> [Span] {
        paragraph.children.compactMap { node in
            switch node.name {
            case "r", "fld":
                let look = node.first("rPr")
                func isOn(_ name: String) -> Bool { ["1", "true"].contains(look?.attributes[name] ?? "") }
                let link = look?.first("hlinkClick")?.relation.flatMap { links[$0] }
                return Span(text: PlainText.clean(node.first("t")?.text ?? ""), isBold: isOn("b"), isItalic: isOn("i"), link: Span.safeLink(link))
            case "br": return Span(text: "\n")
            default: return nil
            }
        }.merged
    }
}

/// Texts of presentations from PowerPoint 97 to 2003.
struct PptReader {
    private struct Header {
        let kind: Int
        let instance: Int
        let isContainer: Bool
        let content: Range<Int>
    }

    private struct Piece {
        let kind: Int
        let text: String
    }

    private static let maximumDepth = 32
    private let stream: Data

    static func read(_ url: URL, limits: Limits) throws -> Document {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let file = try CompoundFile(handle, limits: limits)
        guard let stream = try file.read("PowerPoint Document") else { throw CodedError(.inputTypeMismatch) }
        let user = try file.read("Current User")
        // This number stands for a presentation with a password.
        guard user?.number(12, 4) != 0xF3D1_C4DF else { throw CodedError(.inputProtected) }
        let reader = PptReader(stream: stream)
        var result = Document(notices: [.layoutSimplified])
        for (index, slide) in try reader.slides(lastEdit: user?.number(16, 4)).enumerated() {
            try Task.checkCancellation()
            let hasTitle = slide.contains { [0, 6].contains($0.kind) }
            if index > 0, !hasTitle, !slide.isEmpty { result.blocks.append(.rule) }
            for piece in slide.filter({ [0, 6].contains($0.kind) }) + slide.filter({ ![0, 6].contains($0.kind) }) {
                let lines: [String] = piece.text.split(separator: "\r").map { PlainText.clean(String($0).replacing("\u{B}", with: "\n")) }
                    .filter { !$0.allSatisfy(\.isWhitespace) }
                if [0, 6].contains(piece.kind) {
                    if !lines.isEmpty { result.blocks.append(.heading(level: 1, [Span(text: lines.joined(separator: " "))])) }
                } else {
                    let isList = [1, 7, 8].contains(piece.kind) && lines.count > 1
                    for line in lines {
                        result.blocks.append(isList ? .listItem(level: 0, number: nil, [Span(text: line)]) : .paragraph([Span(text: line)]))
                    }
                }
            }
        }
        if file.contains("Pictures") { result.notices.append(.contentDropped) }
        return result
    }

    private init(stream: Data) { self.stream = stream }

    private func headers(in range: Range<Int>) throws -> [Header] {
        var result: [Header] = []
        var position = range.lowerBound
        while position + 8 <= range.upperBound {
            guard let flags = stream.number(position, 2), let kind = stream.number(position + 2, 2), let length = stream.number(position + 4, 4),
                  position + 8 + length <= range.upperBound else { throw CodedError(.inputDamaged) }
            result.append(Header(kind: kind, instance: flags >> 4, isContainer: flags & 0xF == 0xF, content: position + 8..<position + 8 + length))
            position += 8 + length
        }
        return result
    }

    private func header(at position: Int) throws -> Header {
        guard let length = stream.number(position + 4, 4), let header = try headers(in: position..<min(position + 8 + length, stream.count)).first
        else { throw CodedError(.inputDamaged) }
        return header
    }

    private func text(_ header: Header) -> String {
        let data = stream.dropFirst(header.content.lowerBound).prefix(header.content.count)
        if header.kind == 4_008 { return String(decoding: data.map(UInt16.init), as: UTF16.self) }
        return String(decoding: stride(from: 0, to: data.count - 1, by: 2).compactMap { data.number($0, 2).map(UInt16.init(truncatingIfNeeded:)) }, as: UTF16.self)
    }

    /// Where the newest version of every part begins. Each save adds a list that points to the one before.
    private func places(_ lastEdit: Int?) throws -> [Int: Int] {
        var result: [Int: Int] = [:]
        var next = lastEdit ?? 0
        var (steps, size) = (0, 0)
        while next > 0, steps < 10_000 {
            steps += 1
            let edit = try header(at: next)
            guard edit.kind == 4_085, let before = stream.number(edit.content.lowerBound + 8, 4),
                  let list = stream.number(edit.content.lowerBound + 12, 4) else { throw CodedError(.inputDamaged) }
            let directory = try header(at: list)
            size += directory.content.count
            guard size <= stream.count else { throw CodedError(.inputArchiveUnsafe) }
            var position = directory.content.lowerBound
            while position + 4 <= directory.content.upperBound, let entry = stream.number(position, 4) {
                let (first, count) = (entry & 0xF_FFFF, entry >> 20)
                for index in 0..<count {
                    guard let place = stream.number(position + 4 + 4 * index, 4) else { throw CodedError(.inputDamaged) }
                    if result[first + index] == nil { result[first + index] = place }
                }
                position += 4 + 4 * count
            }
            guard before < next else { break }
            next = before
        }
        return result
    }

    private func slides(lastEdit: Int?) throws -> [[Piece]] {
        let places = try places(lastEdit)
        guard let document = try headers(in: 0..<stream.count).last(where: { $0.kind == 1_000 }) else { throw CodedError(.inputDamaged) }
        var result: [[Piece]] = []
        var size = 0
        for list in try headers(in: document.content) where list.kind == 4_080 && list.instance == 0 {
            // Texts of the outline follow the slide that they belong to.
            var entries: [(place: Int?, outline: [Piece])] = []
            var kind = 4
            for entry in try headers(in: list.content) {
                switch entry.kind {
                case 1_011: entries.append((stream.number(entry.content.lowerBound, 4).flatMap { places[$0] }, []))
                case 3_999: kind = stream.number(entry.content.lowerBound, 4) ?? 4
                case 4_000, 4_008: if !entries.isEmpty { entries[entries.count - 1].outline.append(Piece(kind: kind, text: text(entry))) }
                default: break
                }
            }
            for entry in entries {
                var pieces = entry.outline
                if let place = entry.place {
                    let slide = try header(at: place)
                    guard slide.kind == 1_006 else { throw CodedError(.inputDamaged) }
                    // Slides do not overlap, so together they are never larger than the file.
                    size += slide.content.count
                    guard size <= stream.count else { throw CodedError(.inputArchiveUnsafe) }
                    var current = 4
                    try walk(slide, depth: 0) { header in
                        switch header.kind {
                        case 3_999: current = stream.number(header.content.lowerBound, 4) ?? 4
                        case 4_000, 4_008: pieces.append(Piece(kind: current, text: text(header)))
                        default: break
                        }
                    }
                }
                result.append(pieces)
            }
        }
        return result
    }

    private func walk(_ parent: Header, depth: Int, _ body: (Header) -> Void) throws {
        guard depth < Self.maximumDepth else { throw CodedError(.inputArchiveUnsafe) }
        for header in try headers(in: parent.content) {
            // The box of a text is no container by its flags in some files, but always holds records.
            if header.isContainer || header.kind == 0xF00D { try walk(header, depth: depth + 1, body) } else { body(header) }
        }
    }
}
