import AppKit
import CoreText
import Foundation
import Observability

/// Draws tables on A4 pages. Columns get the width that their texts need, and wide tables continue on further pages.
struct TablePDF {
    private static let margin = 40.0
    private static let padding = 4.0
    private static let widths = 24.0...220.0
    private static let maximumPages = 20_000
    /// Longer runs of empty rows are shortened.
    private static let emptyRows = 3

    private let context: CGContext
    private var page = CGRect(x: 0, y: 0, width: 595, height: 842)
    private var top = 0.0
    private var pages = 0

    static func write(_ book: Workbook, to url: URL, progress: (Double) -> Void) throws {
        guard let context = CGContext(url as CFURL, mediaBox: nil, nil) else { throw CodedError(.conversionFailed) }
        var writer = TablePDF(context: context)
        let sheets = book.sheets.filter { !$0.isEmpty }
        let total = Double(max(1, sheets.reduce(0) { $0 + $1.rows.count }))
        var done = 0.0
        for sheet in sheets {
            try writer.draw(sheet, title: sheets.count > 1 ? sheet.name : nil) { progress((done + $0 * Double(sheet.rows.count)) / total) }
            done += Double(sheet.rows.count)
        }
        if writer.pages > 0 { context.endPage() }
        context.closePDF()
    }

    private init(context: CGContext) { self.context = context }

    private mutating func newPage() throws {
        if pages > 0 { context.endPage() }
        pages += 1
        guard pages <= Self.maximumPages else { throw CodedError(.outputTooLarge) }
        context.beginPage(mediaBox: &page)
        top = page.height - Self.margin
    }

    private static func line(_ text: String, _ size: Double, isBold: Bool = false) -> NSAttributedString {
        let font = NSFont(name: isBold ? "Helvetica-Bold" : "Helvetica", size: size) ?? .systemFont(ofSize: size)
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)])
    }

    private mutating func draw(_ sheet: Sheet, title: String?, progress: (Double) -> Void) throws {
        let columns = sheet.rows.map(\.count).max() ?? 0
        var natural = [Double](repeating: Self.widths.lowerBound, count: columns)
        // The first rows tell enough about the others.
        for row in sheet.rows.prefix(1_000) {
            for (column, cell) in row.enumerated() where cell != .empty && natural[column] < Self.widths.upperBound {
                let text = cell.plainText.split(separator: "\n").max { $0.count < $1.count }.map { String($0.prefix(200)) } ?? ""
                let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(Self.line(text, 9)), nil, nil, nil)
                natural[column] = min(max(natural[column], width + 2 * Self.padding + 1), Self.widths.upperBound)
            }
        }
        let total = natural.reduce(0, +)
        let isWide = total > 595 - 2 * Self.margin
        page.size = isWide ? CGSize(width: 842, height: 595) : CGSize(width: 595, height: 842)
        let room = page.width - 2 * Self.margin
        // Slightly smaller text is better than a table in two halves, tiny text is not.
        let scale = total <= room ? 1 : total * 0.7 <= room ? room / total : 0.8
        var groups: [Range<Int>] = []
        var (start, width) = (0, 0.0)
        for column in 0..<columns {
            if width + natural[column] * scale > room + 0.01, column > start {
                groups.append(start..<column)
                (start, width) = (column, 0)
            }
            width += natural[column] * scale
        }
        groups.append(start..<columns)

        for (index, group) in groups.enumerated() {
            try newPage()
            if let title {
                let heading = CTLineCreateWithAttributedString(Self.line(title, 13, isBold: true))
                context.textPosition = CGPoint(x: Self.margin, y: top - 13)
                CTLineDraw(heading, context)
                top -= 24
            }
            var empty = 0
            for (number, row) in sheet.rows.enumerated() {
                if number % 200 == 0 {
                    try Task.checkCancellation()
                    progress((Double(index) + Double(number) / Double(sheet.rows.count)) / Double(groups.count))
                }
                empty = row.allSatisfy { $0 == .empty } ? empty + 1 : 0
                guard empty <= Self.emptyRows else { continue }
                try autoreleasepool { try draw(row, group, widths: group.map { natural[$0] * scale }, size: 9 * scale) }
            }
        }
    }

    /// One row. A row that is taller than a page continues on the next one.
    private mutating func draw(_ row: [Cell], _ columns: Range<Int>, widths: [Double], size: Double) throws {
        let texts = columns.map { $0 < row.count ? Self.line(row[$0].plainText, size) : NSAttributedString() }
        let padding = Self.padding * size / 9
        let setters = texts.map { $0.length > 0 ? CTFramesetterCreateWithAttributedString($0) : nil }
        var positions = [Int](repeating: 0, count: texts.count)
        let smallest = (size * 1.4).rounded(.up) + 2 * padding
        repeat {
            let height = zip(setters.indices, setters).reduce(smallest) { height, pair in
                guard let setter = pair.1, positions[pair.0] < texts[pair.0].length else { return height }
                let limit = CGSize(width: widths[pair.0] - 2 * padding, height: .greatestFiniteMagnitude)
                let range = CFRange(location: positions[pair.0], length: 0)
                let needed = CTFramesetterSuggestFrameSizeWithConstraints(setter, range, nil, limit, nil).height
                return max(height, needed.rounded(.up) + 2 * padding + 1)
            }
            let full = page.height - 2 * Self.margin
            if height > top - Self.margin, top < page.height - Self.margin, height <= full || top - Self.margin < full / 3 { try newPage() }
            let used = min(height, top - Self.margin)
            var x = Self.margin
            context.setStrokeColor(CGColor(gray: 0.7, alpha: 1))
            var hasMoved = false
            for (index, width) in widths.enumerated() {
                let box = CGRect(x: x, y: top - used, width: width, height: used)
                context.stroke(box, width: 0.5)
                x += width
                guard let setter = setters[index], positions[index] < texts[index].length else { continue }
                let inner = box.insetBy(dx: padding, dy: padding)
                let frame = CTFramesetterCreateFrame(
                    setter, CFRange(location: positions[index], length: 0), CGPath(rect: inner, transform: nil), nil)
                CTFrameDraw(frame, context)
                let visible = CTFrameGetVisibleStringRange(frame).length
                positions[index] += visible
                hasMoved = hasMoved || visible > 0
            }
            top -= used
            guard texts.indices.contains(where: { positions[$0] < texts[$0].length }) else { return }
            guard hasMoved || used < full else { throw CodedError(.conversionFailed) }
            try newPage()
        } while true
    }
}
