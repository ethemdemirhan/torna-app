import AppKit
import FileSecurity
import Foundation
import Observability

/// Draws SVG files with the reader of the system, but only after `SVGCleaner` wrote a harmless copy.
public struct SVGConverter: Converter {
    public var component: LogComponent { .image }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        input == .svg && FormatCatalog.outputs(for: .svg).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let (picture, dropped) = try Self.open(job.input)
        var notices = dropped
        if job.output == .pdf {
            let scale = min(1, 14_400 / max(picture.size.width, picture.size.height))
            var box = CGRect(x: 0, y: 0, width: picture.size.width * scale, height: picture.size.height * scale)
            guard let context = CGContext(job.outputURL() as CFURL, mediaBox: &box, nil) else { throw CodedError(.conversionFailed) }
            context.beginPDFPage(nil)
            Self.draw(picture, in: box, context)
            context.endPDFPage()
            context.closePDF()
        } else {
            let isOpaque = job.output == .jpg || job.output == .bmp
            let longest = max(picture.size.width, picture.size.height)
            // Drawings have no pixels. Small ones are enlarged, so that the result is sharp.
            let image = try Self.render(picture, side: min(max(longest, 2_048), 8_192), isOpaque: false)
            if isOpaque, Self.isTransparent(image) { notices.append(.transparencyFilled) }
            let result = isOpaque ? try Self.render(picture, side: Double(max(image.width, image.height)), isOpaque: true) : image
            try await Image.save(result, [kCGImageDestinationLossyCompressionQuality: job.quality], to: job.outputURL(), as: job.output)
        }
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        if job.output == .pdf {
            guard CGPDFDocument(output as CFURL)?.numberOfPages == 1 else { throw CodedError(.outputInvalid) }
            return
        }
        let source = try Image.source(output, failure: .outputInvalid)
        _ = try Image(source, at: 0, failure: .outputInvalid)
        guard CGImageSourceGetType(source) as String? == Image.type(job.output),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw CodedError(.outputInvalid) }
    }

    static func open(_ url: URL) throws -> (picture: NSImage, notices: [ConversionNotice]) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw CodedError(.inputDamaged) }
        let clean = try SVGCleaner.clean(data)
        guard let picture = NSImage(data: clean.data), picture.size.width.isFinite, picture.size.height.isFinite,
              min(picture.size.width, picture.size.height) > 0,
              max(picture.size.width, picture.size.height) / min(picture.size.width, picture.size.height) < 4_096
        else { throw CodedError(.inputDamaged) }
        return (picture, clean.notices)
    }

    static func render(_ picture: NSImage, side: Double, isOpaque: Bool) throws -> CGImage {
        let scale = side / max(picture.size.width, picture.size.height)
        let (width, height) = (max(1, Int((picture.size.width * scale).rounded())), max(1, Int((picture.size.height * scale).rounded())))
        let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue)
        else { throw CodedError(.conversionFailed) }
        let box = CGRect(x: 0, y: 0, width: width, height: height)
        if isOpaque {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(box)
        }
        draw(picture, in: box, context)
        guard let image = context.makeImage() else { throw CodedError(.conversionFailed) }
        return image
    }

    private static func draw(_ picture: NSImage, in box: CGRect, _ context: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        picture.draw(in: box)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func isTransparent(_ image: CGImage) -> Bool {
        guard let data = image.dataProvider?.data as Data? else { return true }
        return stride(from: 3, to: data.count, by: 4).contains { data[$0] < 255 }
    }
}

/// Writes an SVG again without scripts and without anything that lies outside the file.
/// The reader of macOS opens files that an SVG names, and a few hundred bytes can keep it busy for hours.
enum SVGCleaner {
    static let maximumCost = 1_000_000

    static func clean(_ data: Data) throws -> (data: Data, notices: [ConversionNotice]) {
        var data = data
        // Drawing programs add the name of the SVG standard. Anything between brackets could define entities.
        if let start = data.range(of: Data("<!DOCTYPE".utf8)), let end = data[start.upperBound...].firstIndex(of: UInt8(ascii: ">")) {
            guard !data[start.lowerBound...end].contains(UInt8(ascii: "[")) else { throw CodedError(.inputArchiveUnsafe) }
            data.removeSubrange(start.lowerBound...end)
        }
        try XMLTree.refuseDeclarations(data)
        let writer = Writer()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = writer
        let isValid = parser.parse()
        if let failure = writer.failure { throw failure }
        guard isValid else { throw CodedError(.inputDamaged) }
        try writer.checkCost()
        var notices: [ConversionNotice] = []
        if writer.images > 0 { notices.append(.imagesDropped(writer.images)) }
        if writer.hasDropped { notices.append(.contentDropped) }
        return (Data(writer.result.utf8), notices)
    }

    static func escape(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;").replacing("\"", with: "&quot;")
    }

    private final class Writer: NSObject, XMLParserDelegate {
        private struct Node {
            var children: [Int] = []
            var targets: [String] = []
        }

        var result = ""
        var images = 0
        var hasDropped = false
        var failure: (any Error)?
        private var nodes: [Node] = []
        private var stack: [(name: String, node: Int)] = []
        private var names: [String: Int] = [:]
        /// Depth inside an element that is left out.
        private var skipped = 0
        private var style: String?
        private var rules: [(selector: String, targets: [String])] = []
        /// Element, class and id of every node, which is what most rules of a style sheet look at.
        private var labels: [Set<String>] = []

        func parser(
            _ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String]
        ) {
            let name = local(element)
            guard !stack.isEmpty || name == "svg" else { return stop(parser, CodedError(.inputTypeMismatch)) }
            guard nodes.count < 500_000, stack.count + skipped < XMLTree.maximumDepth else {
                return stop(parser, CodedError(.inputArchiveUnsafe))
            }
            if nodes.count % 10_000 == 0, Task.isCancelled { return stop(parser, CancellationError()) }
            if skipped > 0 { skipped += 1; return }
            if ["script", "foreignobject", "iframe", "audio", "video"].contains(name) {
                hasDropped = true
                skipped = 1
                return
            }
            var node = Node()
            var kept = ""
            for (key, value) in attributes.sorted(by: { $0.key < $1.key }) {
                let plain = local(key)
                // Handlers never run here, but they have no business in a picture either.
                guard !plain.hasPrefix("on"), key.lowercased() != "xml:base" else { continue }
                if plain == "href" || plain == "src" {
                    if value.hasPrefix("#") { node.targets.append(String(value.dropFirst())) } else if name != "a", !Self.isInline(value) {
                        if name == "image" || name == "feimage" { images += 1 } else { hasDropped = true }
                        skipped = 1
                        return
                    } else if name == "a" { continue }
                } else {
                    guard let targets = Self.targets(value) else { hasDropped = true; continue }
                    node.targets += targets
                }
                kept += " \(key)=\"\(escape(value))\""
            }
            nodes.append(node)
            labels.append(Set((attributes["class"] ?? "").split(whereSeparator: \.isWhitespace).map { ".\($0)" } + [name] + (attributes["id"].map { ["#\($0)"] } ?? [])))
            if let parent = stack.last { nodes[parent.node].children.append(nodes.count - 1) }
            if let id = attributes["id"] { names[id] = nodes.count - 1 }
            stack.append((element, nodes.count - 1))
            result += "<\(element)\(kept)>"
            if name == "style" { style = "" }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if skipped > 0 { skipped -= 1; return }
            if let css = style {
                if css.lowercased().contains("@import") || css.contains("\\") || Self.targets(css) == nil { hasDropped = true } else {
                    result += escape(css)
                    rules += Self.rules(css)
                }
                style = nil
            }
            stack.removeLast()
            result += "</\(element)>"
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard skipped == 0, !stack.isEmpty else { return }
            if style != nil { style? += text } else { result += escape(text) }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
        }

        /// Selectors of a style sheet with the names that their rules use.
        private static func rules(_ css: String) -> [(selector: String, targets: [String])] {
            css.replacing(/\/\*(?s:.*?)\*\//, with: "").split(separator: "}").flatMap { rule in
                let parts = rule.split(separator: "{", omittingEmptySubsequences: false)
                let targets = parts.last.flatMap { Self.targets(String($0)) } ?? []
                guard parts.count > 1, !targets.isEmpty else { return [(selector: String, targets: [String])]() }
                return parts[parts.count - 2].split(separator: ",").map { (String($0).trimmingCharacters(in: .whitespacesAndNewlines), targets) }
            }
        }

        /// Adds what a style sheet connects. A selector that is not understood counts for every element.
        private func applyRules() throws {
            guard !rules.isEmpty else { return }
            guard rules.count <= 10_000 else { throw CodedError(.inputArchiveUnsafe) }
            var places: [String: [Int]] = [:]
            for (index, all) in labels.enumerated() { for label in all { places[label, default: []].append(index) } }
            var work = 0
            for rule in rules {
                // A gradient holds nothing that could be drawn again.
                let targets = rule.targets.filter { name in names[name].map { labels[$0].isDisjoint(with: ["lineargradient", "radialgradient"]) } ?? false }
                guard !targets.isEmpty else { continue }
                // The last part names the element itself. One label of it is enough to find all candidates.
                let last = rule.selector.split(whereSeparator: { $0.isWhitespace || ">+~".contains($0) }).last ?? ""
                let label = last.firstMatch(of: /^[A-Za-z][\w\-]*|[.#][\w\-]+/).map { $0.output.hasPrefix(".") || $0.output.hasPrefix("#") ? String($0.output) : $0.output.lowercased() }
                let isClear = label != nil && !last.contains("*") && !last.contains("[") && !last.contains(":")
                let found = isClear ? places[label ?? ""] ?? [] : Array(nodes.indices)
                work += found.count * targets.count
                guard work <= maximumCost else { throw CodedError(.inputArchiveUnsafe) }
                for index in found { nodes[index].targets += targets }
            }
        }

        /// Elements that repeat others can multiply without end, so the drawing is counted first.
        func checkCost() throws {
            try applyRules()
            var costs: [Int: Int] = [:]
            var open: Set<Int> = []
            var work: [(node: Int, isDone: Bool)] = nodes.isEmpty ? [] : [(0, false)]
            func next(_ node: Int) -> [Int] { nodes[node].children + nodes[node].targets.compactMap { names[$0] } }
            while let (node, isDone) = work.popLast() {
                if isDone {
                    open.remove(node)
                    let cost = next(node).reduce(1) { min($0 + (costs[$1] ?? 1), maximumCost + 1) }
                    guard cost <= maximumCost else { throw CodedError(.inputArchiveUnsafe) }
                    costs[node] = cost
                } else if costs[node] == nil {
                    guard open.insert(node).inserted else { throw CodedError(.inputArchiveUnsafe) }
                    work.append((node, true))
                    for other in next(node) where costs[other] == nil {
                        guard !open.contains(other) else { throw CodedError(.inputArchiveUnsafe) }
                        work.append((other, false))
                    }
                }
            }
        }

        private func local(_ name: String) -> String { (name.split(separator: ":").last.map(String.init) ?? name).lowercased() }

        private static func isInline(_ value: String) -> Bool {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["png", "jpeg", "jpg", "gif", "webp"].contains { value.hasPrefix("data:image/\($0);base64,") }
        }

        /// Names inside "url(#name)". Nil when a value points outside the file.
        private static func targets(_ value: String) -> [String]? {
            var result: [String] = []
            var rest = Substring(value)
            while let start = rest.range(of: "url(", options: .caseInsensitive) {
                rest = rest[start.upperBound...]
                let target = rest.prefix { $0 != ")" }.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'"))
                guard target.hasPrefix("#") else { return nil }
                result.append(String(target.dropFirst()))
            }
            return result
        }

        private func stop(_ parser: XMLParser, _ error: any Error) {
            failure = error
            parser.abortParsing()
        }
    }
}
