import CoreFoundation
import FileSecurity
import Foundation
import Observability

/// Turns web pages into the document model. Nothing is loaded, run or laid out, so no browser is needed.
struct HTMLReader {
    private struct Element {
        var name: String
        var isBold = false
        var isItalic = false
        var isCode = false
        var link: String?
        // Inherited by everything inside, so nobody has to search the stack.
        var isPreformatted = false
        var isQuote = false
        var heading: Int?
    }

    private struct List {
        let isOrdered: Bool
        var next: Int
    }

    private static let maximumDepth = 256
    private static let void: Set<String> = ["br", "hr", "img", "input", "meta", "link", "base", "col", "source", "track", "wbr", "area", "param", "embed"]
    private static let raw: Set<String> = ["script", "style", "title", "textarea", "xmp", "noembed", "noframes"]
    /// Left out with everything inside.
    private static let dropped: Set<String> = ["iframe", "object", "video", "audio", "canvas", "svg", "math", "select", "button", "applet", "map"]
    private static let silent: Set<String> = ["head", "template", "noscript", "datalist", "rp", "rt"]
    private static let inline: Set<String> = [
        "a", "abbr", "acronym", "b", "bdi", "bdo", "big", "cite", "code", "data", "del", "dfn", "em", "font", "i", "ins", "kbd", "label",
        "mark", "q", "ruby", "rb", "s", "samp", "small", "span", "strike", "strong", "sub", "sup", "time", "tt", "u", "var", "nobr", "center"]
    /// An open element that ends when another one of its kind begins, and where the search for it stops.
    private static let closes: [String: (names: Set<String>, borders: Set<String>)] = [
        "li": (["li"], ["ul", "ol", "menu", "table"]), "dt": (["dt", "dd"], ["dl", "table"]), "dd": (["dt", "dd"], ["dl", "table"]),
        "tr": (["tr", "td", "th"], ["table"]), "td": (["td", "th"], ["table", "tr"]), "th": (["td", "th"], ["table", "tr"])]

    private let bytes: [UInt8]
    private var document = Document()
    private var spans: [Span] = []
    private var stack: [Element] = []
    private var lists: [List] = []
    private var marker: (level: Int, number: Int?)?
    private var tables = 0
    private var rows: [[[Span]]] = []
    private(set) var images = 0
    private(set) var hasDropped = false

    static func read(_ url: URL) throws -> Document {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw CodedError(.inputDamaged) }
        var reader = HTMLReader(try text(data))
        guard reader.bytes.contains(UInt8(ascii: "<")) else { throw CodedError(.inputTypeMismatch) }
        try reader.run()
        return reader.result
    }

    init(_ text: String) { bytes = Array(text.utf8) }

    var result: Document {
        var result = document
        if images > 0 { result.notices.append(.imagesDropped(images)) }
        if hasDropped { result.notices.append(.contentDropped) }
        return result
    }

    /// Pages name their encoding in the file. Without a name it is UTF-8.
    static func text(_ data: Data) throws -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data, encoding: .utf16) else { throw CodedError(.inputEncodingUnsupported) }
            return text
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let head = String(decoding: data.prefix(2_048), as: UTF8.self)
        guard let match = head.firstMatch(of: /(?i)(?:charset|encoding)\s*=\s*["']?\s*([a-z0-9_:\-]+)/) else { throw CodedError(.inputEncodingUnsupported) }
        let encoding = CFStringConvertIANACharSetNameToEncoding(String(match.1) as CFString)
        guard encoding != kCFStringEncodingInvalidId,
              let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
        else { throw CodedError(.inputEncodingUnsupported) }
        return text
    }

    // MARK: Tags

    mutating func run() throws {
        var position = 0
        var tags = 0
        while position < bytes.count {
            guard let next = bytes[position...].firstIndex(of: UInt8(ascii: "<")) else { break }
            add(position..<next)
            position = next + 1
            guard position < bytes.count else { break }
            switch bytes[position] {
            case UInt8(ascii: "!"), UInt8(ascii: "?"):
                if bytes[position...].starts(with: Array("!--".utf8)) {
                    position = end(of: "-->", from: position + 1) ?? bytes.count
                } else if bytes[position...].starts(with: Array("![CDATA[".utf8)) {
                    let close = end(of: "]]>", from: position) ?? bytes.count
                    add(position + 8..<max(position + 8, min(close, bytes.count) - 3), isRaw: true)
                    position = close
                } else { position = end(of: ">", from: position) ?? bytes.count }
            case UInt8(ascii: "/"):
                let close = end(of: ">", from: position) ?? bytes.count
                let name = Self.name(bytes[(position + 1)..<close])
                position = close
                self.close(name)
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"):
                tags += 1
                if tags % 5_000 == 0 { try Task.checkCancellation() }
                let (name, attributes, isClosed) = tag(&position)
                open(name, attributes, isClosed: isClosed, &position)
            default: add(next..<position)
            }
        }
        add(position..<bytes.count)
        finish()
    }

    /// The place after `mark`.
    private func end(of mark: String, from start: Int) -> Int? {
        let mark = Array(mark.utf8)
        var position = start
        while let found = bytes[position...].firstIndex(of: mark[0]) {
            if bytes[found...].starts(with: mark) { return found + mark.count }
            position = found + 1
        }
        return nil
    }

    private static func name(_ bytes: ArraySlice<UInt8>) -> String {
        let name = bytes.prefix { $0 > 0x20 && $0 != UInt8(ascii: ">") && $0 != UInt8(ascii: "/") }
        let text = String(decoding: name.prefix(40), as: UTF8.self).lowercased()
        return text.split(separator: ":").last.map(String.init) ?? text
    }

    private func tag(_ position: inout Int) -> (name: String, attributes: [String: String], isClosed: Bool) {
        let name = Self.name(bytes[position...])
        var attributes: [String: String] = [:]
        func isSpace(_ byte: UInt8) -> Bool { byte <= 0x20 }
        while position < bytes.count, !isSpace(bytes[position]), bytes[position] != UInt8(ascii: ">"), bytes[position] != UInt8(ascii: "/") { position += 1 }
        while position < bytes.count {
            let byte = bytes[position]
            if byte == UInt8(ascii: ">") { position += 1; return (name, attributes, false) }
            if byte == UInt8(ascii: "/"), position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: ">") {
                position += 2
                return (name, attributes, true)
            }
            if isSpace(byte) || byte == UInt8(ascii: "/") { position += 1; continue }
            let start = position
            position += 1
            while position < bytes.count, !isSpace(bytes[position]), ![UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "/")].contains(bytes[position]) { position += 1 }
            let key = String(decoding: bytes[start..<position].prefix(40), as: UTF8.self).lowercased()
            while position < bytes.count, isSpace(bytes[position]) { position += 1 }
            guard position < bytes.count, bytes[position] == UInt8(ascii: "=") else { attributes[key] = attributes[key] ?? ""; continue }
            position += 1
            while position < bytes.count, isSpace(bytes[position]) { position += 1 }
            guard position < bytes.count else { break }
            let quote = bytes[position]
            let value: ArraySlice<UInt8>
            if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                let close = bytes[(position + 1)...].firstIndex(of: quote) ?? bytes.count
                value = bytes[(position + 1)..<close]
                position = min(close + 1, bytes.count)
            } else {
                value = bytes[position...].prefix { !isSpace($0) && $0 != UInt8(ascii: ">") }
                position = value.endIndex
            }
            attributes[key] = attributes[key] ?? HTMLEntities.decode(String(decoding: value.prefix(4_096), as: UTF8.self))
        }
        return (name, attributes, false)
    }

    // MARK: Structure

    private mutating func open(_ name: String, _ attributes: [String: String], isClosed: Bool, _ position: inout Int) {
        if name == "br" { return add("\n") }
        if name == "img" || name == "image" { images += 1; return }
        if name == "hr" { flush(); if tables == 0 { document.blocks.append(.rule) }; return }
        if name == "embed" || name == "input" { hasDropped = hasDropped || attributes["type"] != "hidden"; return }
        guard !Self.void.contains(name), !isClosed else { return }
        if Self.raw.contains(name) {
            // The content of these elements is no HTML. It ends only with their own end tag.
            var search = position
            while let found = end(of: "</", from: search) {
                if Self.name(bytes[found...]) == name { position = found - 2; return }
                search = found
            }
            position = bytes.count
            return
        }
        let style = attributes["style"]?.lowercased().filter { !$0.isWhitespace } ?? ""
        let isHidden = attributes["hidden"] != nil || style.contains("display:none") || style.contains("visibility:hidden")
        if Self.dropped.contains(name) || Self.silent.contains(name) || isHidden {
            if !Self.silent.contains(name) { hasDropped = true }
            skip(name, &position)
            return
        }
        if !Self.inline.contains(name) { flush() }
        if let rule = Self.closes[name], let index = stack.lastIndex(where: { rule.names.contains($0.name) || rule.borders.contains($0.name) }),
           rule.names.contains(stack[index].name) { leave(to: index) }
        // A new block ends an open paragraph.
        if !Self.inline.contains(name), stack.last?.name == "p" { leave(to: stack.count - 1) }

        switch name {
        case "ul", "menu": lists.append(List(isOrdered: false, next: 1))
        case "ol": lists.append(List(isOrdered: true, next: min(max(attributes["start"].flatMap(Int.init) ?? 1, 0), 1_000_000)))
        case "li":
            if lists.isEmpty { lists.append(List(isOrdered: false, next: 1)) }
            let level = lists.count - 1
            if let value = attributes["value"].flatMap(Int.init) { lists[level].next = min(max(value, 0), 1_000_000) }
            marker = (min(level, 8), lists[level].isOrdered ? lists[level].next : nil)
            lists[level].next += 1
        case "table": tables += 1
        case "tr": if tables == 1 { rows.append([]) }
        case "td", "th":
            if tables == 1 {
                if rows.isEmpty { rows.append([]) }
                rows[rows.count - 1].append([])
            }
        default: break
        }
        guard stack.count < Self.maximumDepth else { return }
        var element = stack.last ?? Element(name: name)
        element.name = name
        switch name {
        case "pre": element.isPreformatted = true
        case "blockquote": element.isQuote = true
        case "h1", "h2", "h3", "h4", "h5", "h6": element.heading = Int(name.dropFirst())
        case "b", "strong": element.isBold = true
        case "i", "em", "cite", "dfn", "var": element.isItalic = true
        case "code", "kbd", "samp", "tt": element.isCode = true
        case "a": element.link = Span.safeLink(attributes["href"])
        default: break
        }
        stack.append(element)
    }

    /// Goes behind the matching end tag. Without one the rest of the page is hidden.
    private func skip(_ name: String, _ position: inout Int) {
        var depth = 1
        while depth > 0, let found = end(of: "<", from: position) {
            position = found
            guard found < bytes.count else { return }
            let isEnd = bytes[found] == UInt8(ascii: "/")
            guard Self.name(bytes[(isEnd ? found + 1 : found)...]) == name else { continue }
            if isEnd { depth -= 1; position = end(of: ">", from: found) ?? bytes.count } else if !tag(&position).isClosed { depth += 1 }
        }
        if depth > 0 { position = bytes.count }
    }

    private mutating func close(_ name: String) {
        guard let index = stack.lastIndex(where: { $0.name == name }) else {
            if name == "p" { flush() }
            return
        }
        leave(to: index)
    }

    private mutating func leave(to index: Int) {
        while stack.count > index {
            guard let last = stack.last else { return }
            if !Self.inline.contains(last.name) { flush() }
            stack.removeLast()
            switch last.name {
            case "ul", "ol", "menu":
                if !lists.isEmpty { lists.removeLast() }
                marker = nil
            case "li": marker = nil
            case "table":
                tables -= 1
                if tables == 0 {
                    let filled = rows.map { $0.map(\.trimmed) }.filter { !$0.isEmpty }
                    if !filled.isEmpty { document.blocks.append(.table(filled)) }
                    rows = []
                }
            default: break
            }
        }
    }

    // MARK: Text

    private mutating func add(_ range: Range<Int>, isRaw: Bool = false) {
        guard !range.isEmpty else { return }
        let text = String(decoding: bytes[range], as: UTF8.self)
        add(isRaw ? text : HTMLEntities.decode(text), collapses: true)
    }

    private mutating func add(_ text: String, collapses: Bool = false) {
        var text = PlainText.clean(text)
        if collapses, !isInCode {
            var result = String.UnicodeScalarView()
            var endsWithSpace = spans.last?.text.last.map { $0 == " " || $0 == "\n" } ?? true
            for scalar in text.unicodeScalars {
                // The protected space is no space here.
                let isSpace = scalar == " " || scalar == "\n" || scalar == "\t"
                if !isSpace { result.append(scalar) } else if !endsWithSpace { result.append(" ") }
                endsWithSpace = isSpace
            }
            text = String(result)
        }
        guard !text.isEmpty else { return }
        let style = stack.last
        spans.append(Span(text: text, isBold: style?.isBold ?? false, isItalic: style?.isItalic ?? false,
                          isCode: !isInCode && style?.isCode ?? false, link: isInCode ? nil : style?.link))
    }

    private var isInCode: Bool { stack.last?.isPreformatted == true }

    private mutating func flush() {
        defer { spans = [] }
        guard !spans.isEmpty else { return }
        if tables > 0 {
            let content = spans.trimmed
            guard !content.isEmpty, let row = rows.indices.last, let cell = rows[row].indices.last else { return }
            if !rows[row][cell].isEmpty { rows[row][cell].append(Span(text: "\n")) }
            rows[row][cell] += content
            return
        }
        if isInCode {
            var code = spans.plainText
            if code.hasPrefix("\n") { code.removeFirst() }
            if code.hasSuffix("\n") { code.removeLast() }
            if !code.isEmpty { document.blocks.append(.code(code)) }
            return
        }
        let content = spans.trimmed
        guard !content.isEmpty else { return }
        if let marker {
            document.blocks.append(.listItem(level: marker.level, number: marker.number, content))
            self.marker = nil
        } else if let level = stack.last?.heading { document.blocks.append(.heading(level: level, content)) } else {
            document.blocks.append(stack.last?.isQuote == true ? .quote(content) : .paragraph(content))
        }
    }

    private mutating func finish() {
        flush()
        leave(to: 0)
        if tables > 0 || !rows.isEmpty { document.blocks.append(.table(rows)) }
    }
}

/// Writes tags that are also valid XML, so the same code serves EPUB.
enum HTMLWriter {
    private static let style = """
        body{font-family:-apple-system,Helvetica,Arial,sans-serif;line-height:1.5;max-width:46em;margin:2em auto;padding:0 1em}\
        table{border-collapse:collapse}td{border:1px solid #999;padding:.3em .6em;vertical-align:top}\
        pre{white-space:pre-wrap;font-family:Menlo,monospace;font-size:.85em}blockquote{border-left:3px solid #999;margin-left:0;padding-left:1em}
        """

    static func write(_ document: Document) -> String {
        "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\"/>\n<title>\(XMLTree.escape(title(document)))</title>\n<style>\(style)</style>\n</head>\n<body>\n\(body(document.blocks))</body>\n</html>\n"
    }

    /// The first heading, or the beginning of the text.
    static func title(_ document: Document) -> String {
        let heading = document.blocks.first { if case .heading = $0 { true } else { false } }
        let text = (heading ?? document.blocks.first { !$0.plainText.allSatisfy(\.isWhitespace) })?.plainText ?? ""
        return String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
    }

    static func body(_ blocks: [Block]) -> String {
        var result = ""
        var lists: [Bool] = []
        func closeLists(to depth: Int) {
            while lists.count > depth { result += "</li></\(lists.removeLast() ? "ol" : "ul")>\n" }
        }
        for block in blocks {
            guard case .listItem(let level, let number, let spans) = block else {
                closeLists(to: 0)
                switch block {
                case .heading(let level, let spans): result += "<h\(min(max(level, 1), 6))>\(inline(spans))</h\(min(max(level, 1), 6))>\n"
                case .paragraph(let spans): result += "<p>\(inline(spans))</p>\n"
                case .quote(let spans): result += "<blockquote><p>\(inline(spans))</p></blockquote>\n"
                case .code(let text): result += "<pre>\(XMLTree.escape(text))</pre>\n"
                case .rule: result += "<hr/>\n"
                case .table(let rows):
                    let content = rows.map { row in "<tr>\(row.map { "<td>\(inline($0))</td>" }.joined())</tr>\n" }.joined()
                    result += "<table>\n\(content)</table>\n"
                case .listItem: break
                }
                continue
            }
            let depth = min(max(level, 0), 8) + 1
            let isOrdered = number != nil
            closeLists(to: depth)
            if lists.count == depth, lists.last != isOrdered { closeLists(to: depth - 1) }
            if lists.count == depth { result += "</li>\n<li>" } else {
                while lists.count < depth {
                    // A step over several levels needs items without a text.
                    let isLast = lists.count == depth - 1
                    let start = isLast && number ?? 1 != 1 ? " start=\"\(number ?? 1)\"" : ""
                    result += "<\(isLast && isOrdered ? "ol" : "ul")\(start)><li>"
                    lists.append(isLast && isOrdered)
                }
            }
            result += inline(spans)
        }
        closeLists(to: 0)
        return result
    }

    private static func inline(_ spans: [Span]) -> String {
        spans.merged.map { span in
            var text = XMLTree.escape(span.text).replacing("\n", with: "<br/>")
            if span.isCode { text = "<code>\(text)</code>" }
            if span.isItalic { text = "<em>\(text)</em>" }
            if span.isBold { text = "<strong>\(text)</strong>" }
            if let link = Span.safeLink(span.link) { text = "<a href=\"\(XMLTree.escape(link))\">\(text)</a>" }
            return text
        }.joined()
    }
}
