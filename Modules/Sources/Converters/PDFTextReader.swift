import AppKit
import FileSecurity
import Foundation
import Observability
import PDFKit
import Vision

/// Guesses structure from font size and position. When a guess is not safe, the text stays plain.
struct PDFTextReader {
    struct Segment {
        var spans: [Span]
        var minX: Double
        var maxX: Double
    }

    struct Line {
        var segments: [Segment]
        var minY: Double
        var maxY: Double
        var size: Double
        var isRecognized = false

        var spans: [Span] {
            segments.enumerated().flatMap { $0.offset == 0 ? $0.element.spans : [Span(text: " ")] + $0.element.spans }.merged
        }
        var minX: Double { segments.first?.minX ?? 0 }
        var maxX: Double { segments.map(\.maxX).max() ?? 0 }
    }

    static func read(_ job: ConversionJob) throws -> Document {
        let source = try pages(job)
        let sizes = HeadingSizes(source.pages.joined())
        return Document(blocks: source.pages.flatMap { blocks($0, sizes) }, notices: source.notices)
    }

    static func pages(_ job: ConversionJob) throws -> (pages: [[Line]], notices: [ConversionNotice]) {
        let source = try PDFSource.open(job.input, limits: job.limits, readsText: true, password: job.password)
        var pages: [[Line]] = []
        var images = 0
        var isRecognized = false
        for index in 0..<source.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = source.page(at: index) else { throw CodedError(.inputDamaged) }
                var lines = lines(page)
                let pictures = PDFSource.imageCount(page)
                if lines.reduce(0, { $0 + $1.spans.plainText.count }) < 5, pictures > 0 || !page.annotations.isEmpty {
                    lines = try recognize(page)
                    if !lines.isEmpty { isRecognized = true }
                } else { images += pictures }
                pages.append(lines)
            }
            job.progress(0.9 * Double(index + 1) / Double(source.pageCount))
        }
        var notices: [ConversionNotice] = [.layoutSimplified]
        if isRecognized { notices.append(.textRecognized) }
        if images > 0 { notices.append(.imagesDropped(images)) }
        return (pages, notices)
    }

    // MARK: Lines

    static func lines(_ page: PDFPage) -> [Line] {
        guard let all = page.selection(for: page.bounds(for: .cropBox)) else { return [] }
        var result: [Line] = []
        for selection in all.selectionsByLine() {
            guard let text = selection.attributedString, text.length > 0,
                  !text.string.allSatisfy(\.isWhitespace) else { continue }
            let bounds = selection.bounds(for: page)
            let size = (text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize ?? bounds.height
            let line = Line(
                segments: segments(selection, text, page, bounds: bounds, size: size),
                minY: bounds.minY, maxY: bounds.maxY, size: size)
            append(line, to: &result)
        }
        return joinLateColumns(result)
    }

    static func isSameRow(_ first: Line, _ second: Line) -> Bool {
        let overlap = min(first.maxY, second.maxY) - max(first.minY, second.minY)
        return overlap > 0.6 * min(first.maxY - first.minY, second.maxY - second.minY)
    }

    /// PDFKit can hand out the last columns of a table after everything else on the page.
    /// Three or more short parts beside rows that already have columns belong to them. Columns of running text never do.
    private static func joinLateColumns(_ lines: [Line]) -> [Line] {
        guard lines.count <= 5_000, lines.contains(where: { $0.segments.count > 1 }) else { return lines }
        var result: [Line] = []
        var index = 0
        while index < lines.count {
            var row = 0
            var matches: [Int] = []
            for line in lines[index...] {
                guard line.spans.plainText.count <= 40,
                      let place = result[row...].firstIndex(where: { $0.segments.count > 1 && isSameRow($0, line) && $0.maxX <= line.minX }) else { break }
                matches.append(place)
                row = place + 1
            }
            if matches.count >= 3 {
                for (offset, place) in matches.enumerated() { result[place].segments += lines[index + offset].segments }
                index += matches.count
            } else {
                result.append(lines[index])
                index += 1
            }
        }
        return result
    }

    /// Cells of one table row can arrive as separate lines at the same height.
    private static func append(_ line: Line, to lines: inout [Line]) {
        if let last = lines.last {
            if isSameRow(last, line), line.minX >= last.maxX {
                lines[lines.count - 1].segments += line.segments
                return
            }
        }
        lines.append(line)
    }

    /// Splits a line where the gap is much wider than a space.
    private static func segments(
        _ selection: PDFSelection, _ text: NSAttributedString, _ page: PDFPage, bounds: CGRect, size: Double
    ) -> [Segment] {
        let whole = [Segment(spans: spans(text, NSRange(location: 0, length: text.length)), minX: bounds.minX, maxX: bounds.maxX)]
        guard selection.numberOfTextRanges(on: page) == 1 else { return whole }
        // The range also counts the line break. Character positions come from the range,
        // because PDFKit numbers single characters without line breaks.
        let range = selection.range(at: 0, on: page)
        guard range.length >= text.length, range.length < 2_000 else { return whole }
        var result: [Segment] = []
        var start = 0
        var edges: (minX: Double, maxX: Double)?
        func close(_ end: Int) {
            guard let edges else { return }
            let spans = spans(text, NSRange(location: start, length: end - start))
            if !spans.isEmpty { result.append(Segment(spans: spans, minX: edges.minX, maxX: edges.maxX)) }
        }
        for word in words(text.string as NSString) {
            guard let part = page.selection(for: NSRange(location: range.location + word.location, length: word.length))
            else { return whole }
            let box = part.bounds(for: page)
            if let known = edges, box.minX - known.maxX > 1.5 * size {
                close(word.location)
                (start, edges) = (word.location, nil)
            }
            edges = (min(edges?.minX ?? box.minX, box.minX), max(edges?.maxX ?? box.maxX, box.maxX))
        }
        close(text.length)
        return result.isEmpty ? whole : result
    }

    private static func words(_ text: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var start: Int?
        for index in 0...text.length {
            let isSpace = index == text.length || Unicode.Scalar(text.character(at: index))
                .map(CharacterSet.whitespacesAndNewlines.contains) ?? false
            if isSpace, let first = start {
                result.append(NSRange(location: first, length: index - first))
                start = nil
            } else if !isSpace, start == nil { start = index }
        }
        return result
    }

    private static func spans(_ text: NSAttributedString, _ range: NSRange) -> [Span] {
        var result: [Span] = []
        text.enumerateAttribute(.font, in: range) { font, part, _ in
            let traits = (font as? NSFont)?.fontDescriptor.symbolicTraits ?? []
            result.append(Span(
                text: PlainText.clean(text.attributedSubstring(from: part).string).replacing("\n", with: " "),
                isBold: traits.contains(.bold), isItalic: traits.contains(.italic)))
        }
        return result.trimmed
    }

    /// Text of a scanned page, recognised on this Mac.
    private static func recognize(_ page: PDFPage) throws -> [Line] {
        let image = try PDFSource.render(page, dotsPerInch: 200, maximumPixels: 30_000_000)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        do {
            let known = try request.supportedRecognitionLanguages()
            request.recognitionLanguages = ["en-US", "tr-TR", "de-DE", "fr-FR", "es-ES"].filter(known.contains)
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch { throw CodedError(.conversionFailed) }
        let (width, height) = (Double(image.width) * 72 / 200, Double(image.height) * 72 / 200)
        var result: [Line] = []
        for observation in request.results ?? [] {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            let box = observation.boundingBox
            append(Line(
                segments: [Segment(spans: [Span(text: PlainText.clean(text))], minX: box.minX * width, maxX: box.maxX * width)],
                minY: box.minY * height, maxY: box.maxY * height, size: box.height * height * 0.8, isRecognized: true),
                to: &result)
        }
        return result
    }

    // MARK: Structure

    /// The most common size is body text. Clearly larger sizes are headings.
    struct HeadingSizes {
        private let levels: [Double]

        init(_ lines: some Sequence<Line>) {
            var counts: [Double: Int] = [:]
            for line in lines where !line.isRecognized {
                counts[Self.rounded(line.size), default: 0] += line.spans.plainText.count
            }
            let body = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? 0
            levels = Array(counts.keys.filter { $0 >= body * 1.15 }.sorted(by: >).prefix(6))
        }

        func level(_ line: Line) -> Int? {
            guard !line.isRecognized, line.segments.count == 1, line.spans.plainText.count <= 150 else { return nil }
            return levels.firstIndex(of: Self.rounded(line.size)).map { $0 + 1 }
        }

        private static func rounded(_ size: Double) -> Double { (size * 2).rounded() / 2 }
    }

    static func blocks(_ lines: [Line], _ sizes: HeadingSizes) -> [Block] {
        var result: [Block] = []
        var itemStarts: [Double] = []
        let right = lines.map(\.maxX).max() ?? 0
        let width = right - (lines.map(\.minX).min() ?? 0)
        var previous: Line?
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let rows = tableRows(lines[index...])
            if rows > 0 {
                result.append(.table(lines[index..<(index + rows)].map { $0.segments.map(\.spans) }))
                index += rows
                previous = nil
                continue
            }
            index += 1
            defer { previous = line }
            let isNear = previous.map {
                abs($0.size - line.size) <= max(0.5, line.isRecognized ? line.size * 0.3 : 0)
                    && $0.minY - line.maxY < 0.8 * line.size && $0.minY > line.minY
            } ?? false
            if let level = sizes.level(line) {
                // A heading is bold anyway.
                let spans = line.spans.allSatisfy(\.isBold) ? [Span(text: line.spans.plainText)] : line.spans
                if isNear, case .heading(level, let first)? = result.last {
                    result[result.count - 1] = .heading(level: level, join(first, spans, with: " "))
                } else { result.append(.heading(level: level, spans)) }
                continue
            }
            if let (number, spans) = listItem(line.spans) {
                if case .listItem? = result.last {} else { itemStarts = [] }
                itemStarts.removeAll { $0 > line.minX + 3 }
                if itemStarts.last.map({ line.minX - $0 > 3 }) ?? true { itemStarts.append(line.minX) }
                result.append(.listItem(level: itemStarts.count - 1, number: number, spans))
                continue
            }
            // A line that stopped early ended on purpose, so its line break is kept.
            let separator = previous.map { $0.maxX < right - 0.2 * width } ?? false ? "\n" : " "
            switch result.last {
            case .paragraph(let spans)? where isNear:
                result[result.count - 1] = .paragraph(join(spans, line.spans, with: separator))
            case .listItem(let level, let number, let spans)? where isNear && line.minX > (previous?.minX ?? 0) - 1:
                result[result.count - 1] = .listItem(level: level, number: number, join(spans, line.spans, with: " "))
            default: result.append(.paragraph(line.spans))
            }
        }
        return result
    }

    private static func join(_ first: [Span], _ second: [Span], with separator: String) -> [Span] {
        var first = first
        switch first.last?.text.last {
        case "\u{AD}": first[first.count - 1].text.removeLast()
        // Could be a hyphenated word or a compound. Nothing is added or removed.
        case "-": break
        default: first.append(Span(text: separator, isBold: first.last?.isBold ?? false, isItalic: first.last?.isItalic ?? false))
        }
        return (first + second).merged
    }

    /// Number of leading lines that form a table: three or more rows with aligned, short cells.
    private static func tableRows(_ lines: ArraySlice<Line>) -> Int {
        guard let first = lines.first, first.segments.count >= 2 else { return 0 }
        let rows = lines.prefix { line in
            line.segments.count == first.segments.count && zip(line.segments, first.segments).allSatisfy {
                abs($0.minX - $1.minX) <= first.size || abs($0.maxX - $1.maxX) <= first.size
            }
        }
        let lengths = rows.flatMap { $0.segments.map { $0.spans.plainText.count } }
        // Long cells mean two text columns rather than a table.
        return rows.count >= 3 && lengths.reduce(0, +) <= 30 * lengths.count ? rows.count : 0
    }

    private static func listItem(_ spans: [Span]) -> (number: Int?, spans: [Span])? {
        let text = spans.plainText
        var length = 0
        var number: Int?
        if let first = text.first, "•◦▪▫‣●○■–-*".contains(first) {
            length = 1
        } else {
            let digits = text.prefix { $0.isASCII && $0.isNumber }
            guard (1...3).contains(digits.count), let mark = text.dropFirst(digits.count).first, mark == "." || mark == ")"
            else { return nil }
            (length, number) = (digits.count + 1, Int(digits))
        }
        guard text.dropFirst(length).first?.isWhitespace == true else { return nil }
        var rest = spans
        while length > 0, let first = rest.first {
            let removed = min(length, first.text.count)
            rest[0].text.removeFirst(removed)
            length -= removed
            if rest[0].text.isEmpty { rest.removeFirst() }
        }
        rest = rest.trimmed
        return rest.isEmpty ? nil : (number, rest)
    }
}
