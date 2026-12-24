import Foundation
import Observability

enum Markdown {
    // MARK: Reading

    static func read(_ text: String) throws -> Document {
        let source: AttributedString
        do {
            source = try AttributedString(markdown: text, options: .init(
                allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible))
        } catch { throw CodedError(.inputDamaged) }

        var document = Document()
        var images = 0
        var current: (intent: PresentationIntent?, spans: [Span])?
        var table: (identity: Int, columns: Int, rows: [(identity: Int, cells: [[Span]])])?
        var startedItems: Set<Int> = []

        func flushTable() {
            if let table { document.blocks.append(.table(table.rows.map { $0.cells.map(\.trimmed) })) }
            table = nil
        }
        func flush() {
            guard let block = current else { return }
            current = nil
            if let cell = Cell(block.intent) {
                if table?.identity != cell.table { flushTable() }
                var open = table ?? (cell.table, cell.columns, [])
                if open.rows.last?.identity != cell.row {
                    open.rows.append((cell.row, Array(repeating: [], count: open.columns)))
                }
                if cell.column < open.columns { open.rows[open.rows.count - 1].cells[cell.column] = block.spans }
                table = open
                return
            }
            flushTable()
            document.blocks.append(contentsOf: self.block(block.intent, block.spans.merged, &startedItems))
        }

        for run in source.runs {
            let style = run.inlinePresentationIntent ?? []
            // Raw HTML is never carried into another format.
            if style.contains(.inlineHTML) || style.contains(.blockHTML) {
                if !document.notices.contains(.contentDropped) { document.notices.append(.contentDropped) }
                continue
            }
            if current == nil || current?.intent != run.presentationIntent {
                flush()
                current = (run.presentationIntent, [])
            }
            if run.imageURL != nil { images += 1 }
            current?.spans.append(Span(
                text: String(source[run.range].characters), isBold: style.contains(.stronglyEmphasized),
                isItalic: style.contains(.emphasized), isCode: style.contains(.code),
                link: Span.safeLink(run.link?.absoluteString)))
        }
        flush()
        flushTable()
        if images > 0 { document.notices.append(.imagesDropped(images)) }
        return document
    }

    private struct Cell {
        var (table, row, column, columns) = (0, 0, 0, 0)

        init?(_ intent: PresentationIntent?) {
            var isCell = false
            for component in intent?.components ?? [] {
                switch component.kind {
                case .tableCell(let index): (column, isCell) = (index, true)
                case .tableRow, .tableHeaderRow: row = component.identity
                case .table(let all): (table, columns) = (component.identity, all.count)
                default: break
                }
            }
            if !isCell { return nil }
        }
    }

    private static func block(
        _ intent: PresentationIntent?, _ spans: [Span], _ startedItems: inout Set<Int>
    ) -> [Block] {
        var level = -1
        var item: (identity: Int, ordinal: Int)?
        var isOrdered: Bool?
        var isQuote = false
        // From the innermost to the outermost component.
        for component in intent?.components ?? [] {
            switch component.kind {
            case .header(let level): return [.heading(level: min(max(level, 1), 6), spans)]
            case .codeBlock:
                var code = spans.plainText
                if code.hasSuffix("\n") { code.removeLast() }
                return [.code(code)]
            case .thematicBreak: return [.rule]
            case .listItem(let ordinal): if item == nil { item = (component.identity, ordinal) }
            case .orderedList, .unorderedList:
                level += 1
                if isOrdered == nil { isOrdered = component.kind == .orderedList }
            case .blockQuote: isQuote = true
            default: break
            }
        }
        // Only the first paragraph of an item gets the bullet.
        if let item, startedItems.insert(item.identity).inserted {
            return [.listItem(level: max(level, 0), number: isOrdered == true ? item.ordinal : nil, spans)]
        }
        return spans.isEmpty ? [] : [isQuote ? .quote(spans) : .paragraph(spans)]
    }

    // MARK: Writing

    static func write(_ document: Document) -> String {
        var result = ""
        var previousLevel: Int?
        for block in document.blocks {
            var text: String
            var level: Int?
            switch block {
            case .heading(let depth, let spans):
                text = String(repeating: "#", count: min(max(depth, 1), 6)) + " "
                    + inline(spans.trimmed).replacing("\\\n", with: " ")
            case .paragraph(let spans): text = inline(spans.trimmed)
            case .quote(let spans): text = "> " + inline(spans.trimmed).replacing("\n", with: "\n> ")
            case .listItem(let wanted, let number, let spans):
                // Deeper than one step would turn the item into a code block.
                let depth = min(max(wanted, 0), previousLevel.map { $0 + 1 } ?? 0)
                level = depth
                let indent = String(repeating: "    ", count: depth)
                text = indent + (number.map { "\($0). " } ?? "- ")
                    + inline(spans.trimmed).replacing("\n", with: "\n\(indent)    ")
            case .code(let code):
                let fence = String(repeating: "`", count: max(3, longestRun(of: "`", in: code) + 1))
                text = "\(fence)\n\(code)\n\(fence)"
            case .table(let rows): text = table(rows)
            case .rule: text = "---"
            }
            guard !text.allSatisfy(\.isWhitespace) else { continue }
            if !result.isEmpty { result += level != nil && previousLevel != nil ? "\n" : "\n\n" }
            result += text
            previousLevel = level
        }
        return result + "\n"
    }

    private static func table(_ rows: [[[Span]]]) -> String {
        let columns = rows.map(\.count).max() ?? 0
        guard columns > 0 else { return "" }
        var lines = rows.map { row in
            let cells = (0..<columns).map { index in
                index < row.count ? inline(row[index].trimmed).replacing("\\\n", with: " ") : ""
            }
            return "| " + cells.joined(separator: " | ") + " |"
        }
        lines.insert("|" + String(repeating: " --- |", count: columns), at: 1)
        return lines.joined(separator: "\n")
    }

    static func inline(_ spans: [Span]) -> String {
        var result = ""
        for span in spans.merged {
            // Markers must touch the text, so spaces at the edges move outside.
            let leading = String(span.text.prefix(while: \.isWhitespace))
            let rest = span.text.dropFirst(leading.count)
            let trailing = String(rest.reversed().prefix(while: \.isWhitespace).reversed())
            let core = String(rest.dropLast(trailing.count))
            var text = escapeBreaks(leading)
            if !core.isEmpty {
                var body = span.isCode && !core.contains("\n") ? code(core) : escape(core)
                if span.isItalic { body = "*\(body)*" }
                if span.isBold { body = "**\(body)**" }
                if let link = Span.safeLink(span.link) { body = "[\(body)](<\(escapeLink(link))>)" }
                text += body
            }
            result += text + escapeBreaks(trailing)
        }
        // Characters that only have a meaning at the start of a line.
        return result.split(separator: "\n", omittingEmptySubsequences: false).map(protectLineStart).joined(separator: "\n")
    }

    private static func escape(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\`*_[]<>&|~$".contains(character) { result.append("\\") }
            result.append(character == "\n" ? "\\\n" : String(character))
        }
        return result
    }

    private static func escapeBreaks(_ text: String) -> String { text.replacing("\n", with: "\\\n") }

    private static func escapeLink(_ link: String) -> String {
        link.replacing("<", with: "%3C").replacing(">", with: "%3E").replacing("\\", with: "%5C")
            .filter { !$0.isWhitespace }
    }

    private static func code(_ text: String) -> String {
        let fence = String(repeating: "`", count: longestRun(of: "`", in: text) + 1)
        let padding = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
        return fence + padding + text + padding + fence
    }

    private static func protectLineStart(_ line: Substring) -> String {
        // Four spaces would start a code block.
        let text = line.drop { $0 == " " || $0 == "\t" }
        guard let first = text.first else { return "" }
        if "#+-=".contains(first) { return "\\" + text }
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        if !digits.isEmpty, let mark = text.dropFirst(digits.count).first, mark == "." || mark == ")" {
            return digits + "\\" + text.dropFirst(digits.count)
        }
        return String(text)
    }

    private static func longestRun(of character: Character, in text: String) -> Int {
        var (longest, current) = (0, 0)
        for each in text {
            current = each == character ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }
}
