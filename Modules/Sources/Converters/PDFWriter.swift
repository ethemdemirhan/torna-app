import AppKit
import CoreText
import Foundation
import Observability

/// Lays a document out on A4 pages. The text stays selectable and searchable.
struct PDFWriter {
    private static let page = CGRect(x: 0, y: 0, width: 595, height: 842)
    private static let area = page.insetBy(dx: 57, dy: 57)

    private let context: CGContext
    private var top = Self.area.maxY
    private var isPageOpen = false

    static func write(_ document: Document, to url: URL, progress: (Double) -> Void) throws {
        guard let context = CGContext(url as CFURL, mediaBox: nil, nil) else { throw CodedError(.conversionFailed) }
        var writer = PDFWriter(context: context)
        for (index, block) in document.blocks.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool { try writer.draw(block) }
            progress(Double(index + 1) / Double(document.blocks.count))
        }
        if writer.isPageOpen { context.endPage() }
        context.closePDF()
    }

    private init(context: CGContext) { self.context = context }

    private mutating func draw(_ block: Block) throws {
        switch block {
        case .heading(let level, let spans):
            let size = [21.0, 17, 15, 13, 12, 11][min(max(level, 1), 6) - 1]
            // Keeps a heading together with the first lines of its text.
            if top - Self.area.minY < size * 5 { newPage() }
            top -= size * 0.5
            try flow(text(spans.map { var span = $0; span.isBold = true; return span }, size: size))
        case .paragraph(let spans): try flow(text(spans))
        case .quote(let spans): try flow(text(spans), indent: 20)
        case .listItem(let level, let number, let spans):
            let indent = 20.0 * Double(min(level, 8) + 1)
            try flow(text(spans), indent: indent, marker: number.map { "\($0)." } ?? "•", spacing: 3)
        case .code(let code): try flow(text([Span(text: code, isCode: true)]), indent: 10)
        case .rule:
            openPage(height: 14)
            context.setStrokeColor(CGColor(gray: 0.6, alpha: 1))
            context.stroke(CGRect(x: Self.area.minX, y: top - 5, width: Self.area.width, height: 0), width: 0.5)
            top -= 14
        case .table(let rows): try table(rows)
        }
    }

    private func text(_ spans: [Span], size: Double = 11) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.lineSpacing = size * 0.2
        for span in spans {
            var traits: NSFontDescriptor.SymbolicTraits = []
            if span.isBold { traits.insert(.bold) }
            if span.isItalic { traits.insert(.italic) }
            let size = span.isCode ? size * 0.85 : size
            let family = NSFont(name: span.isCode ? "Menlo" : "Helvetica", size: size) ?? .systemFont(ofSize: size)
            let font = NSFont(descriptor: family.fontDescriptor.withSymbolicTraits(traits), size: size) ?? family
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .paragraphStyle: style, .foregroundColor: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)]
            if let link = Span.safeLink(span.link).flatMap(URL.init(string:)) {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor(srgbRed: 0.02, green: 0.39, blue: 0.76, alpha: 1)
            }
            result.append(NSAttributedString(string: span.text, attributes: attributes))
        }
        return result
    }

    private mutating func newPage() {
        if isPageOpen { context.endPage() }
        var box = Self.page
        context.beginPage(mediaBox: &box)
        isPageOpen = true
        top = Self.area.maxY
    }

    private mutating func openPage(height: Double) {
        if !isPageOpen || top - Self.area.minY < height { newPage() }
    }

    /// Fills page after page until the whole text is drawn.
    private mutating func flow(
        _ text: NSAttributedString, indent: Double = 0, marker: String? = nil, spacing: Double = 8
    ) throws {
        guard text.length > 0 else { return }
        let setter = CTFramesetterCreateWithAttributedString(text)
        var position = 0
        openPage(height: 16)
        while position < text.length {
            try Task.checkCancellation()
            let box = CGRect(x: Self.area.minX + indent, y: Self.area.minY, width: Self.area.width - indent,
                             height: top - Self.area.minY)
            let frame = CTFramesetterCreateFrame(
                setter, CFRange(location: position, length: 0), CGPath(rect: box, transform: nil), nil)
            let visible = CTFrameGetVisibleStringRange(frame).length
            guard visible > 0 else {
                // Not even one line fits, although the page is empty.
                guard top < Self.area.maxY else { throw CodedError(.conversionFailed) }
                newPage()
                continue
            }
            if position == 0, let marker {
                let line = CTLineCreateWithAttributedString(self.text([Span(text: marker)]))
                context.textPosition = CGPoint(x: box.minX - 16, y: firstBaseline(frame, in: box))
                CTLineDraw(line, context)
            }
            top = draw(frame, text: text, in: box)
            position += visible
            if position < text.length { newPage() }
        }
        top -= spacing
    }

    private func origins(_ frame: CTFrame, count: Int) -> [CGPoint] {
        var origins = [CGPoint](repeating: .zero, count: count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        return origins
    }

    private func firstBaseline(_ frame: CTFrame, in box: CGRect) -> Double {
        box.minY + (origins(frame, count: CFArrayGetCount(CTFrameGetLines(frame))).first?.y ?? 0)
    }

    /// Draws a frame with clickable links and returns the bottom of its last line.
    private func draw(_ frame: CTFrame, text: NSAttributedString, in box: CGRect) -> Double {
        CTFrameDraw(frame, context)
        guard let lines = CTFrameGetLines(frame) as? [CTLine] else { return box.minY }
        let origins = origins(frame, count: lines.count)
        var bottom = box.maxY
        for (line, origin) in zip(lines, origins) {
            var (ascent, descent, leading) = (CGFloat(0), CGFloat(0), CGFloat(0))
            CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            bottom = box.minY + origin.y - descent
            let range = CTLineGetStringRange(line)
            text.enumerateAttribute(.link, in: NSRange(location: range.location, length: range.length)) { value, part, _ in
                guard let url = value as? URL else { return }
                let start = CTLineGetOffsetForStringIndex(line, part.location, nil)
                let end = CTLineGetOffsetForStringIndex(line, part.location + part.length, nil)
                context.setURL(url as CFURL, for: CGRect(
                    x: box.minX + origin.x + start, y: bottom, width: end - start, height: ascent + descent))
            }
        }
        return bottom
    }

    private mutating func table(_ rows: [[[Span]]]) throws {
        let columns = max(1, rows.map(\.count).max() ?? 1)
        let width = Self.area.width / Double(columns)
        let padding = 4.0
        for row in rows {
            try Task.checkCancellation()
            let cells = row.map { text($0, size: 10) }
            let setters = cells.map { CTFramesetterCreateWithAttributedString($0) }
            let limit = CGSize(width: max(width - 2 * padding, 10), height: .greatestFiniteMagnitude)
            let height = setters.map {
                CTFramesetterSuggestFrameSizeWithConstraints($0, CFRange(location: 0, length: 0), nil, limit, nil).height
            }.reduce(12, max).rounded(.up) + 2 * padding + 1
            guard height <= Self.area.height, width > 30 else {
                // A row that is taller than a page, or has too many columns, is written as normal text.
                for cell in cells { try flow(cell) }
                continue
            }
            openPage(height: height)
            context.setStrokeColor(CGColor(gray: 0.6, alpha: 1))
            for column in 0..<columns {
                let box = CGRect(x: Self.area.minX + Double(column) * width, y: top - height, width: width, height: height)
                context.stroke(box, width: 0.5)
                guard column < cells.count, cells[column].length > 0 else { continue }
                let inner = box.insetBy(dx: padding, dy: padding)
                let frame = CTFramesetterCreateFrame(
                    setters[column], CFRange(location: 0, length: 0), CGPath(rect: inner, transform: nil), nil)
                _ = draw(frame, text: cells[column], in: inner)
            }
            top -= height
        }
        top -= 10
    }
}
