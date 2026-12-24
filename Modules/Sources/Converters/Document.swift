import Foundation
import Observability

/// Text with the few properties that every document format here can express.
struct Span: Equatable {
    var text: String
    var isBold = false
    var isItalic = false
    var isCode = false
    var link: String?

    func hasSameStyle(as other: Span) -> Bool {
        isBold == other.isBold && isItalic == other.isItalic && isCode == other.isCode && link == other.link
    }

    /// Only links that open a page or a mail window. "javascript:" and "file:" become plain text.
    static func safeLink(_ text: String?) -> String? {
        guard let text, text.utf8.count <= 2_048, let scheme = URLComponents(string: text)?.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else { return nil }
        return text
    }
}

enum Block: Equatable {
    case heading(level: Int, [Span])
    case paragraph([Span])
    case quote([Span])
    /// `number` is nil for bullets.
    case listItem(level: Int, number: Int?, [Span])
    case code(String)
    case table([[[Span]]])
    case rule
}

struct Document {
    var blocks: [Block] = []
    var notices: [ConversionNotice] = []

    var hasText: Bool {
        blocks.contains { !$0.plainText.allSatisfy(\.isWhitespace) }
    }
}

extension Block {
    var plainText: String {
        switch self {
        case .heading(_, let spans), .paragraph(let spans), .quote(let spans), .listItem(_, _, let spans): spans.plainText
        case .code(let text): text
        case .table(let rows): rows.map { $0.map(\.plainText).joined(separator: "\t") }.joined(separator: "\n")
        case .rule: ""
        }
    }
}

extension [Span] {
    var plainText: String { map(\.text).joined() }

    /// Joins neighbours with the same style and drops empty pieces.
    var merged: [Span] {
        reduce(into: []) { result, span in
            guard !span.text.isEmpty else { return }
            if let last = result.last, last.hasSameStyle(as: span) {
                result[result.count - 1].text += span.text
            } else { result.append(span) }
        }
    }

    var trimmed: [Span] {
        var spans = merged
        while let first = spans.first {
            spans[0].text = String(first.text.drop(while: \.isWhitespace))
            if spans[0].text.isEmpty { spans.removeFirst() } else { break }
        }
        while var last = spans.popLast() {
            while last.text.last?.isWhitespace == true { last.text.removeLast() }
            if !last.text.isEmpty { spans.append(last); break }
        }
        return spans
    }
}
