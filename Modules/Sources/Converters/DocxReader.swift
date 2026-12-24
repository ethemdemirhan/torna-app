import FileSecurity
import Foundation
import Observability

/// Reads text and basic structure. Macros, embedded objects and remote content are never touched.
struct DocxReader {
    private struct Style {
        var level: Int?
        var list: (number: String, level: Int)?
        var parent: String?
    }

    private struct Level {
        var format: String?
        var start: Int
    }

    private var links: [String: String] = [:]
    private var styles: [String: Style] = [:]
    /// List id to the format of each level.
    private var lists: [String: [Int: Level]] = [:]
    private var counters: [String: [Int: Int]] = [:]
    private var images = 0
    private var hasDropped = false
    private var blocks: [Block] = []

    static func read(_ url: URL, limits: Limits) throws -> Document {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let archive = try ZipArchive(handle, limits: limits)
        guard let main = try archive.read("word/document.xml") else { throw CodedError(.inputDamaged) }
        var reader = DocxReader()
        if let data = try archive.read("word/_rels/document.xml.rels") { reader.loadLinks(try XMLTree.parse(data)) }
        if let data = try archive.read("word/styles.xml") { reader.loadStyles(try XMLTree.parse(data)) }
        if let data = try archive.read("word/numbering.xml") { reader.loadLists(try XMLTree.parse(data)) }
        guard let body = try XMLTree.parse(main).first("body") else { throw CodedError(.inputDamaged) }
        reader.walk(body)

        var notices: [ConversionNotice] = []
        if reader.images > 0 { notices.append(.imagesDropped(reader.images)) }
        if reader.hasDropped { notices.append(.contentDropped) }
        return Document(blocks: reader.blocks, notices: notices)
    }

    // MARK: Side files

    private mutating func loadLinks(_ root: XMLNode) {
        for link in root.all("Relationship") where link.attributes["Type"]?.hasSuffix("/hyperlink") == true {
            if let id = link.attributes["Id"] { links[id] = Span.safeLink(link.attributes["Target"]) }
        }
    }

    private mutating func loadStyles(_ root: XMLNode) {
        for node in root.all("style") {
            guard let id = node.attributes["styleId"] else { continue }
            var style = Style(parent: node.first("basedOn")?.value)
            let name = node.first("name")?.value?.lowercased() ?? ""
            if name == "title" {
                style.level = 1
            } else if name.hasPrefix("heading "), let level = Int(name.dropFirst(8)), (1...6).contains(level) {
                style.level = level
            } else if let outline = node.first("pPr")?.first("outlineLvl")?.value.flatMap(Int.init), (0...5).contains(outline) {
                style.level = outline + 1
            }
            style.list = Self.list(node.first("pPr"))
            styles[id] = style
        }
    }

    private mutating func loadLists(_ root: XMLNode) {
        var formats: [String: [Int: Level]] = [:]
        for node in root.all("abstractNum") {
            guard let id = node.attributes["abstractNumId"] else { continue }
            for level in node.all("lvl") {
                guard let index = level.attributes["ilvl"].flatMap({ Int($0) }) else { continue }
                formats[id, default: [:]][index] = Level(
                    format: level.first("numFmt")?.value, start: level.first("start")?.value.flatMap(Int.init) ?? 1)
            }
        }
        for node in root.all("num") {
            guard let id = node.attributes["numId"], let target = node.first("abstractNumId")?.value else { continue }
            lists[id] = formats[target]
            for change in node.all("lvlOverride") {
                guard let index = change.attributes["ilvl"].flatMap({ Int($0) }),
                      let start = change.first("startOverride")?.value.flatMap(Int.init) else { continue }
                lists[id]?[index]?.start = start
            }
        }
    }

    private static func list(_ properties: XMLNode?) -> (number: String, level: Int)? {
        guard let node = properties?.first("numPr"), let number = node.first("numId")?.value else { return nil }
        return (number, min(max(node.first("ilvl")?.value.flatMap(Int.init) ?? 0, 0), 8))
    }

    private func inherited<Value>(_ id: String?, _ value: (Style) -> Value?) -> Value? {
        var id = id
        // A damaged file may contain a circle of styles.
        for _ in 0..<20 {
            guard let current = id.flatMap({ styles[$0] }) else { return nil }
            if let found = value(current) { return found }
            id = current.parent
        }
        return nil
    }

    // MARK: Body

    private mutating func walk(_ parent: XMLNode) {
        for node in parent.children {
            switch node.name {
            case "p": paragraph(node)
            case "tbl": blocks.append(.table(table(node)))
            case "sdt", "sdtContent", "ins", "moveTo", "customXml", "smartTag": walk(node)
            case "sectPr": if node.contains(["headerReference", "footerReference"]) { hasDropped = true }
            default: continue
            }
        }
    }

    private mutating func paragraph(_ node: XMLNode) {
        let properties = node.first("pPr")
        if properties?.first("sectPr")?.contains(["headerReference", "footerReference"]) == true { hasDropped = true }
        let style = properties?.first("pStyle")?.value
        let spans = spans(node, link: nil).merged
        guard !spans.isEmpty else { return }
        if let level = inherited(style, { $0.level }) {
            blocks.append(.heading(level: level, spans))
        } else if let list = Self.list(properties) ?? inherited(style, { $0.list }), list.number != "0",
                  let format = lists[list.number]?[list.level]?.format, format != "none" {
            blocks.append(.listItem(level: list.level, number: format == "bullet" ? nil : next(list), spans))
        } else {
            blocks.append(.paragraph(spans))
        }
    }

    private mutating func next(_ list: (number: String, level: Int)) -> Int {
        var levels = (counters[list.number] ?? [:]).filter { $0.key <= list.level }
        // The start comes from the file, so it may be any number.
        let start = min(max(lists[list.number]?[list.level]?.start ?? 1, 0), 1_000_000)
        let number = levels[list.level].map { $0 + 1 } ?? start
        levels[list.level] = number
        counters[list.number] = levels
        return number
    }

    private mutating func table(_ node: XMLNode) -> [[[Span]]] {
        node.all("tr").map { row in
            row.all("tc").map { cell in
                // Everything inside a cell, including inner tables, becomes lines of text.
                let outer = blocks
                blocks = []
                walk(cell)
                let inner = blocks
                blocks = outer
                var spans: [Span] = []
                for block in inner {
                    if !spans.isEmpty { spans.append(Span(text: "\n")) }
                    switch block {
                    case .heading(_, let content), .paragraph(let content), .quote(let content),
                         .listItem(_, _, let content): spans += content
                    default: spans.append(Span(text: block.plainText))
                    }
                }
                return spans.merged
            }
        }
    }

    private mutating func spans(_ parent: XMLNode, link: String?) -> [Span] {
        var result: [Span] = []
        for node in parent.children {
            switch node.name {
            case "r": result += run(node, link: link)
            case "hyperlink": result += spans(node, link: node.attributes["id"].flatMap { links[$0] } ?? link)
            case "ins", "moveTo", "smartTag", "sdt", "sdtContent", "fldSimple", "customXml":
                result += spans(node, link: link)
            case "oMath", "oMathPara": hasDropped = true
            default: continue
            }
        }
        return result
    }

    private mutating func run(_ node: XMLNode, link: String?) -> [Span] {
        let properties = node.first("rPr")
        // The author hid this text, so it must not show up in the result.
        if properties?.isOn("vanish") == true {
            hasDropped = true
            return []
        }
        var text = ""
        for child in node.children {
            switch child.name {
            case "t": text += child.text
            case "tab": text += "\t"
            case "br": if child.attributes["type"] == nil || child.attributes["type"] == "textWrapping" { text += "\n" }
            case "cr": text += "\n"
            case "noBreakHyphen": text += "-"
            case "drawing", "pict", "object", "AlternateContent":
                // The alternative holds the same picture twice.
                let content = child.name == "AlternateContent" ? child.first("Choice") ?? child : child
                if content.contains(["txbxContent"]) || !content.contains(["blip", "imagedata"]) {
                    hasDropped = true
                } else { images += 1 }
            case "footnoteReference", "endnoteReference", "commentReference": hasDropped = true
            default: continue
            }
        }
        return [Span(
            text: PlainText.clean(text), isBold: properties?.isOn("b") == true,
            isItalic: properties?.isOn("i") == true, link: link)]
    }
}
