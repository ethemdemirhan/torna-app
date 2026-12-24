import FileSecurity
import Foundation
import Observability

enum PlainText {
    static func load(_ url: URL) throws -> String {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw CodedError(.inputDamaged) }
        let isWide = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let text = String(data: data, encoding: isWide ? .utf16 : .utf8)
        else { throw CodedError(.inputEncodingUnsupported) }
        return clean(text)
    }

    /// One kind of line ending, no byte order mark, no control characters.
    static func clean(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.replacing("\r\n", with: "\n").unicodeScalars {
            switch scalar.value {
            case 0x0D, 0x2028, 0x2029: result.append("\n")
            case 0x09, 0x0A: result.append(scalar)
            case 0..<0x20, 0x7F..<0xA0, 0xFEFF, 0xFFFE, 0xFFFF: continue
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// Empty lines separate paragraphs. Other line breaks are kept.
    static func read(_ text: String) -> Document {
        var blocks: [Block] = []
        var lines: [Substring] = []
        func flush() {
            if !lines.isEmpty { blocks.append(.paragraph([Span(text: lines.joined(separator: "\n"))])) }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy(\.isWhitespace) { flush() } else { lines.append(line) }
        }
        flush()
        return Document(blocks: blocks)
    }

    static func write(_ document: Document) -> String {
        var result = ""
        var previousWasItem = false
        for block in document.blocks {
            var text = block.plainText
            var isItem = false
            if case .listItem(let level, let number, _) = block {
                isItem = true
                text = String(repeating: "    ", count: level) + (number.map { "\($0). " } ?? "• ") + text
            }
            guard !text.allSatisfy(\.isWhitespace) else { continue }
            if !result.isEmpty { result += isItem && previousWasItem ? "\n" : "\n\n" }
            result += text
            previousWasItem = isItem
        }
        return result + "\n"
    }
}
