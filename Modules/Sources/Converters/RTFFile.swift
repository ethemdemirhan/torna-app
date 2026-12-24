import CoreFoundation
import FileSecurity
import Foundation
import Observability

/// Reads text and basic structure. Objects, pictures and fields that could load something are never touched.
struct RTFReader {
    private enum Place { case text, skipped, fonts, styles, instruction, listText }

    private struct State {
        var place = Place.text
        var isBold = false
        var isItalic = false
        var isHidden = false
        var font = 0
        var link: String?
        /// Characters after a Unicode character that only old programs read.
        var replacements = 1
    }

    private struct Paragraph {
        var outline: Int?
        var style: Int?
        var level = 0
        var isInTable = false
        var isItem = false
    }

    private static let maximumDepth = 1_000
    /// Left out without a word, because they hold no content of the author.
    private static let silent: Set<String> = [
        "colortbl", "info", "listtable", "listoverridetable", "themedata", "colorschememapping", "latentstyles", "datastore", "generator",
        "rsidtbl", "xmlnstbl", "mmathPr", "filetbl", "nonshppict", "pgptbl", "revtbl", "expandedcolortbl", "bkmkstart", "bkmkend", "falt", "panose"]
    private static let lost: Set<String> = [
        "header", "headerl", "headerr", "headerf", "footer", "footerl", "footerr", "footerf", "footnote", "annotation", "object", "atnid", "atnauthor", "shptxt", "shp"]
    private static let characters = [
        "tab": "\t", "line": "\n", "emdash": "—", "endash": "–", "bullet": "•", "lquote": "‘", "rquote": "’", "ldblquote": "“",
        "rdblquote": "”", "emspace": "\u{2003}", "enspace": "\u{2002}", "zwj": "\u{200D}", "zwnj": "\u{200C}", "softline": "\n"]

    private let bytes: [UInt8]
    private var state = State()
    private var stack: [State] = []
    private var paragraph = Paragraph()
    private var document = Document()
    private var spans: [Span] = []
    private var rows: [[[Span]]] = []
    private var cells: [[Span]] = []
    private var cell: [Span] = []
    /// Letters wait here until their encoding is certain.
    private var pending: [UInt8] = []
    private var units: [UInt16] = []
    private var toSkip = 0
    private var codePage: UInt32 = 1_252
    private var fonts: [Int: (codePage: UInt32?, name: String)] = [:]
    private var styles: [Int: String] = [:]
    private var name = ""
    private var number = 0
    private var instruction = ""
    private var listText = ""
    private var images = 0
    private var hasDropped = false

    static func read(_ url: URL) throws -> Document {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw CodedError(.inputDamaged) }
        guard data.starts(with: Data("{\\rtf".utf8)) else { throw CodedError(.inputTypeMismatch) }
        var reader = RTFReader(bytes: [UInt8](data))
        try reader.run()
        return reader.document
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private mutating func run() throws {
        var position = 0
        while position < bytes.count {
            let byte = bytes[position]
            position += 1
            if position % 1_000_000 == 0 { try Task.checkCancellation() }
            switch byte {
            case UInt8(ascii: "{"):
                flushText()
                guard stack.count < Self.maximumDepth else { throw CodedError(.inputArchiveUnsafe) }
                stack.append(state)
                toSkip = 0
            case UInt8(ascii: "}"):
                flushText()
                endGroup()
                guard let last = stack.popLast() else { break }
                state = last
                toSkip = 0
                if stack.isEmpty { position = bytes.count }
            case UInt8(ascii: "\\"): try control(&position)
            case 0x0A, 0x0D, 0x00: continue
            default: letter(byte)
            }
        }
        flushText()
        endParagraph(isLast: true)
        flushTable()
        guard stack.isEmpty else { throw CodedError(.inputDamaged) }
        if images > 0 { document.notices.append(.imagesDropped(images)) }
        if hasDropped { document.notices.append(.contentDropped) }
    }

    // MARK: Control words

    private mutating func control(_ position: inout Int) throws {
        guard position < bytes.count else { return }
        let first = bytes[position]
        func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) }
        guard isLetter(first) else {
            position += 1
            switch first {
            case UInt8(ascii: "'"):
                guard position + 2 <= bytes.count, let value = UInt8(String(decoding: bytes[position..<position + 2], as: UTF8.self), radix: 16)
                else { throw CodedError(.inputDamaged) }
                position += 2
                letter(value)
            case UInt8(ascii: "\\"), UInt8(ascii: "{"), UInt8(ascii: "}"): letter(first)
            case UInt8(ascii: "~"): add("\u{A0}")
            case UInt8(ascii: "_"): add("\u{2011}")
            case 0x0A, 0x0D: flushText(); endParagraph()
            case UInt8(ascii: "*"):
                // A group that a program may leave out when it does not know it.
                let known = ["\\fldinst", "\\shppict", "\\listtext"].contains { bytes[position...].starts(with: Array($0.utf8)) }
                if !known, state.place != .fonts, state.place != .styles { flushText(); state.place = .skipped }
            default: break
            }
            return
        }
        let start = position
        while position < bytes.count, isLetter(bytes[position]), position - start < 32 { position += 1 }
        let word = String(decoding: bytes[start..<position], as: UTF8.self)
        let digits = position
        if position < bytes.count, bytes[position] == UInt8(ascii: "-") { position += 1 }
        while position < bytes.count, (0x30...0x39).contains(bytes[position]), position - digits < 11 { position += 1 }
        let value = Int(String(decoding: bytes[digits..<position], as: UTF8.self))
        if position < bytes.count, bytes[position] == 0x20 { position += 1 }
        if word == "bin" {
            position = min(bytes.count, position + max(0, value ?? 0))
            return
        }
        if word == "u", let value {
            if !pending.isEmpty { flushLetters() }
            units.append(UInt16(truncatingIfNeeded: value))
            toSkip = state.replacements
            return
        }
        if let character = Self.characters[word] {
            toSkip = 0
            add(character)
            return
        }
        flushText()
        toSkip = 0
        apply(word, value)
    }

    private mutating func apply(_ word: String, _ value: Int?) {
        let isOn = value != 0
        switch word {
        case "ansicpg": codePage = UInt32(clamping: value ?? 1_252)
        case "mac": codePage = 10_000
        case "pc": codePage = 437
        case "pca": codePage = 850
        case "uc": state.replacements = min(max(value ?? 1, 0), 100)
        case "fonttbl": state.place = .fonts
        case "stylesheet": state.place = .styles
        case "fldinst": if state.place != .skipped { state.place = .instruction; instruction = "" }
        case "fldrslt": state.link = Self.link(instruction) ?? state.link
        case "listtext", "pntext": if state.place != .skipped { state.place = .listText; listText = "" }
        case "pict": if state.place != .skipped { images += 1 }; state.place = .skipped
        // How the text system of macOS names a picture.
        case "NeXTGraphic": if state.place != .skipped { images += 1 }; state.place = .skipped
        case "shppict": break
        case _ where Self.silent.contains(word): state.place = .skipped
        case _ where Self.lost.contains(word):
            if state.place != .skipped { hasDropped = true }
            state.place = .skipped
        case "f":
            if state.place == .fonts { number = value ?? 0; name = "" }
            state.font = value ?? 0
        case "fcharset": if state.place == .fonts { fonts[number, default: (nil, "")].codePage = Self.codePage(charset: value ?? 0) }
        case "s":
            if state.place == .styles { number = value ?? 0; name = "" } else { paragraph.style = value }
        case "plain": (state.isBold, state.isItalic, state.isHidden, state.font) = (false, false, false, 0)
        case "b": state.isBold = isOn
        case "i": state.isItalic = isOn
        case "v": state.isHidden = isOn
        case "pard": paragraph = Paragraph()
        case "outlinelevel": paragraph.outline = value
        case "ls": paragraph.isItem = isOn
        case "ilvl": paragraph.level = min(max(value ?? 0, 0), 8)
        case "intbl": paragraph.isInTable = true
        case "par", "sect", "page", "column": if state.place == .text { endParagraph() }
        case "cell": if state.place == .text { endParagraph(isLast: true); cells.append(cell.trimmed); cell = [] }
        case "nestcell", "nestrow": if state.place == .text { endParagraph() }
        case "row":
            if state.place == .text {
                if !cells.isEmpty { rows.append(cells) }
                cells = []
            }
        default: break
        }
    }

    private static func link(_ instruction: String) -> String? {
        guard let match = instruction.firstMatch(of: /HYPERLINK\s+(?:"([^"]*)"|([^\s\\]+))/) else { return nil }
        return Span.safeLink((match.1 ?? match.2).map(String.init))
    }

    private static func codePage(charset: Int) -> UInt32? {
        [77: 10_000, 128: 932, 129: 949, 130: 1_361, 134: 936, 136: 950, 161: 1_253, 162: 1_254, 163: 1_258, 177: 1_255, 178: 1_256,
         186: 1_257, 204: 1_251, 222: 874, 238: 1_250, 0: 1_252][charset]
    }

    // MARK: Text

    private mutating func letter(_ byte: UInt8) {
        if toSkip > 0 { toSkip -= 1; return }
        if !units.isEmpty { flushUnits() }
        pending.append(byte)
    }

    private mutating func add(_ text: String) {
        flushText()
        store(text)
    }

    private mutating func flushText() {
        flushUnits()
        flushLetters()
    }

    private mutating func flushUnits() {
        guard !units.isEmpty else { return }
        let text = String(decoding: units, as: UTF16.self)
        units = []
        store(text)
    }

    private mutating func flushLetters() {
        guard !pending.isEmpty else { return }
        let page = state.place == .text ? fonts[state.font]?.codePage ?? codePage : codePage
        let encoding = CFStringConvertWindowsCodepageToEncoding(page)
        let known = encoding == kCFStringEncodingInvalidId ? CFStringEncoding(CFStringBuiltInEncodings.windowsLatin1.rawValue) : encoding
        let data = Data(pending)
        pending = []
        let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(known)))
            ?? String(data: data, encoding: .isoLatin1) ?? ""
        store(text)
    }

    private mutating func store(_ text: String) {
        switch state.place {
        case .skipped: return
        case .fonts, .styles: name += text
        case .instruction: if instruction.utf8.count < 10_000 { instruction += text }
        case .listText: if listText.utf8.count < 100 { listText += text }
        case .text:
            guard !state.isHidden else { hasDropped = true; return }
            // The place of a picture in files of macOS.
            let text = PlainText.clean(text.replacing("\u{FFFC}", with: ""))
            let font = fonts[state.font]?.name.lowercased() ?? ""
            let isCode = ["menlo", "courier", "consolas", "monaco", "mono"].contains { font.contains($0) }
            spans.append(Span(text: text, isBold: state.isBold, isItalic: state.isItalic, isCode: isCode, link: state.link))
        }
    }

    // MARK: Structure

    private mutating func endGroup() {
        let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "; \n"))
        if state.place == .fonts, !clean.isEmpty {
            fonts[number, default: (nil, "")].name = clean
            name = ""
        }
        if state.place == .styles, !clean.isEmpty {
            styles[number] = clean.lowercased()
            name = ""
        }
    }

    private mutating func endParagraph(isLast: Bool = false) {
        defer {
            spans = []
            listText = ""
        }
        if paragraph.isInTable || !cells.isEmpty {
            if !spans.isEmpty {
                if !cell.isEmpty { cell.append(Span(text: "\n")) }
                cell += spans
            }
            return
        }
        flushTable()
        let content = spans.trimmed
        guard !content.isEmpty else { return }
        let style = paragraph.style.flatMap { styles[$0] } ?? ""
        let heading = style.hasPrefix("heading ") ? Int(style.dropFirst(8).prefix(1)) : paragraph.outline.map { $0 + 1 }
        let marker = listText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let heading, (1...6).contains(heading) {
            document.blocks.append(.heading(level: heading, content.map { var span = $0; span.isBold = false; return span }.merged))
        } else if paragraph.isItem || !marker.isEmpty {
            let digits = marker.prefix(while: \.isNumber)
            document.blocks.append(.listItem(level: paragraph.level, number: Int(digits.prefix(6)), content))
        } else if style.contains("quote") { document.blocks.append(.quote(content)) } else if content.allSatisfy(\.isCode) {
            document.blocks.append(.code(content.plainText))
        } else { document.blocks.append(.paragraph(content)) }
    }

    private mutating func flushTable() {
        if !cells.isEmpty { rows.append(cells) }
        if !rows.isEmpty { document.blocks.append(.table(rows)) }
        (cells, rows, cell) = ([], [], [])
    }
}

enum RTFWriter {
    static func write(_ document: Document) throws -> Data {
        var body = ""
        // Every ordered list gets its own number, otherwise the second list would continue the first.
        var starts: [Int] = []
        var isInOrderedList = false
        for block in document.blocks {
            try Task.checkCancellation()
            var isOrdered = false
            switch block {
            case .heading(let level, let spans):
                let level = min(max(level, 1), 6)
                body += "\\pard\\plain\\s\(level)\\sb240\\sa80\\keepn\\outlinelevel\(level - 1)\\b\\fs\([32, 28, 26, 24, 22, 22][level - 1]) \(runs(spans, keepsBold: true))\\par\n"
            case .paragraph(let spans): body += "\\pard\\plain\\sa120\\fs22 \(runs(spans))\\par\n"
            case .quote(let spans): body += "\\pard\\plain\\s7\\li567\\sa120\\fs22 \(runs(spans))\\par\n"
            case .code(let text): body += "\\pard\\plain\\sa120\\fs18 \(runs([Span(text: text, isCode: true)]))\\par\n"
            case .rule: body += "\\pard\\plain\\brdrb\\brdrs\\brdrw10\\brsp20\\par\n"
            case .listItem(let level, let number, let spans):
                let level = min(max(level, 0), 8)
                isOrdered = number != nil || isInOrderedList && level > 0
                if let number, !isInOrderedList { starts.append(level == 0 ? min(max(number, 0), 1_000_000) : 1) }
                let list = number == nil ? 1 : starts.count + 1
                let marker = number.map { "\($0)." } ?? "\\u8226 ?"
                body += "\\pard\\plain\\ls\(list)\\ilvl\(level)\\li\(720 * (level + 1))\\fi-360\\sa40\\fs22{\\listtext\\tab \(marker)\\tab}\(runs(spans))\\par\n"
            case .table(let rows):
                let columns = max(1, rows.map(\.count).max() ?? 1)
                for row in rows {
                    body += "\\trowd\\trgaph108" + (1...columns).map {
                        "\\clbrdrt\\brdrs\\brdrw10\\clbrdrl\\brdrs\\brdrw10\\clbrdrb\\brdrs\\brdrw10\\clbrdrr\\brdrs\\brdrw10\\cellx\(9_000 * $0 / columns)"
                    }.joined() + "\n"
                    for column in 0..<columns { body += "\\pard\\plain\\intbl\\fs22 \(runs(column < row.count ? row[column] : []))\\cell\n" }
                    body += "\\row\n"
                }
                body += "\\pard\\plain\\par\n"
            }
            isInOrderedList = isOrdered
        }
        let sheet = (1...6).map { "{\\s\($0)\\outlinelevel\($0 - 1)\\b heading \($0);}" }.joined()
        let result = "{\\rtf1\\ansi\\ansicpg1252\\uc1\\deff0{\\fonttbl{\\f0\\fswiss\\fcharset0 Helvetica;}{\\f1\\fmodern\\fcharset0 Menlo;}}"
            + "{\\colortbl;\\red5\\green99\\blue193;}{\\stylesheet{\\s0 Normal;}\(sheet){\\s7 Quote;}}\n\(lists(starts))\n\\paperw11906\\paperh16838\\margl1134\\margr1134\\margt1134\\margb1134\n\(body)}\n"
        return Data(result.utf8)
    }

    private static func lists(_ starts: [Int]) -> String {
        func list(_ id: Int, _ start: Int?) -> String {
            let levels = (0...8).map { level in
                let format = start == nil ? "\\levelnfc23\\levelnfcn23" : "\\levelnfc0\\levelnfcn0"
                let text = start == nil ? "\\'01\\u8226 ?;" : "\\'02\\'0\(level).;"
                let places = start == nil ? "" : "\\'01"
                return "{\\listlevel\(format)\\leveljc0\\leveljcn0\\levelfollow0\\levelstartat\(level == 0 ? start ?? 1 : 1)\\levelspace0\\levelindent0{\\leveltext\(text)}{\\levelnumbers\(places);}\\fi-360\\li\(720 * (level + 1))}"
            }.joined()
            return "{\\list\\listtemplateid\(id)\(levels){\\listname ;}\\listid\(id)}"
        }
        let table = list(1, nil) + starts.enumerated().map { list($0.offset + 2, $0.element) }.joined()
        let overrides = (1...starts.count + 1).map { "{\\listoverride\\listid\($0)\\listoverridecount0\\ls\($0)}" }.joined()
        return "{\\*\\listtable\(table)}{\\*\\listoverridetable\(overrides)}"
    }

    private static func runs(_ spans: [Span], keepsBold: Bool = false) -> String {
        spans.merged.map { span in
            var style = ""
            if span.isCode { style += "\\f1" }
            if span.isBold, !keepsBold { style += "\\b" }
            if span.isItalic { style += "\\i" }
            let text = escape(span.text)
            guard let link = Span.safeLink(span.link) else { return style.isEmpty ? text : "{\(style) \(text)}" }
            let target = escape(link.replacing("\"", with: "%22").replacing("\\", with: "%5C"))
            return "{\\field{\\*\\fldinst{HYPERLINK \"\(target)\"}}{\\fldrslt{\(style)\\cf1\\ul \(text)}}}"
        }.joined()
    }

    static func escape(_ text: String) -> String {
        var result = ""
        for unit in text.utf16 {
            switch unit {
            case 0x5C, 0x7B, 0x7D: result += "\\" + String(decoding: [unit], as: UTF16.self)
            case 0x09: result += "\\tab "
            case 0x0A: result += "\\line "
            case 0x20..<0x7F: result += String(decoding: [unit], as: UTF16.self)
            case 0x80...: result += "\\u\(Int16(bitPattern: unit)) ?"
            default: continue
            }
        }
        return result
    }
}
