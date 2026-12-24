import FileSecurity
import Foundation
import ImageIO
import Observability
import PDFKit

/// PDF pages as sheets of a workbook or as slides.
public struct PDFOfficeConverter: Converter {
    public var component: LogComponent { .pdf }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        input == .pdf && (output == .xlsx || output == .pptx)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let output = job.outputURL()
        if job.output == .pptx {
            let (data, notices) = try PptxWriter.write(job)
            try TableConverter.save(data, to: output)
            return Conversion(outputs: [output], notices: notices)
        }
        let source = try PDFTextReader.pages(job)
        let sheets = source.pages.enumerated().map { Sheet(name: String($0.offset + 1), rows: PDFSheet.rows($0.element)) }.filter { !$0.isEmpty }
        guard !sheets.isEmpty else { throw CodedError(.inputNoText) }
        try TableConverter.save(XlsxFile.write(Workbook(sheets: sheets)), to: output)
        return Conversion(outputs: [output], notices: source.notices)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        var limits = job.limits
        // Our own output may hold more than an untrusted file is allowed to.
        (limits.archivePartBytes, limits.archiveBytes, limits.archiveRatio, limits.tableCells) = (.max, .max, 2_000, .max)
        let isValid: Bool
        do {
            if job.output == .pptx {
                let document = try PptxReader.read(output, limits: limits)
                isValid = document.hasText || document.notices.contains { if case .imagesDropped = $0 { true } else { false } }
            } else { isValid = try XlsxFile.read(output, limits: limits).sheets.contains { !$0.isEmpty } }
        } catch is CancellationError { throw CancellationError() } catch { throw CodedError(.outputInvalid) }
        guard isValid else { throw CodedError(.outputInvalid) }
    }
}

/// Every line becomes a row, so nothing of a page is lost. Lines with several parts share columns.
enum PDFSheet {
    static func rows(_ lines: [PDFTextReader.Line]) -> [[Cell]] {
        let lines = sorted(lines)
        var result: [[Cell]] = []
        var index = 0
        while index < lines.count {
            let run = lines[index...].prefix { $0.segments.count > 1 }
            guard !run.isEmpty else {
                result.append([cell(lines[index].spans)])
                index += 1
                continue
            }
            let columns = columns(run)
            for line in run {
                var row = [Cell](repeating: .empty, count: columns?.count ?? line.segments.count)
                for (place, segment) in line.segments.enumerated() {
                    let column = columns?.firstIndex { $0.lowerBound <= segment.minX && segment.maxX <= $0.upperBound } ?? place
                    row[column] = cell(segment.spans)
                }
                result.append(row)
            }
            index += run.count
        }
        return result
    }

    /// From top to bottom. Whatever lies at the same height shares a row, in whatever order the page names it.
    private static func sorted(_ lines: [PDFTextReader.Line]) -> [PDFTextReader.Line] {
        var result: [PDFTextReader.Line] = []
        for line in lines.sorted(by: { $0.maxY > $1.maxY }) {
            if let last = result.last, PDFTextReader.isSameRow(last, line) {
                result[result.count - 1].segments += line.segments
            } else { result.append(line) }
        }
        for index in result.indices { result[index].segments.sort { $0.minX < $1.minX } }
        return result
    }

    /// Ranges in which parts of different rows lie above each other. Without a safe answer the parts are only counted.
    private static func columns(_ lines: ArraySlice<PDFTextReader.Line>) -> [ClosedRange<Double>]? {
        let ranges = lines.flatMap { $0.segments.map { $0.minX...max($0.minX, $0.maxX) } }.sorted { $0.lowerBound < $1.lowerBound }
        var result: [ClosedRange<Double>] = []
        for range in ranges {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else { result.append(range) }
        }
        // One long cell can join two columns. Then two parts of a row would fall into the same place.
        let isSafe = lines.allSatisfy { line in
            Set(line.segments.map { segment in result.firstIndex { $0.contains(segment.minX) } }).count == line.segments.count
        }
        return isSafe && result.count <= SheetGrid.maximumColumns ? result : nil
    }

    private static func cell(_ spans: [Span]) -> Cell { Cell.clean(spans.plainText.trimmingCharacters(in: .whitespaces)).recognized }
}

/// One slide for every page. Text stays editable and keeps its place. Pages without usable text become pictures.
enum PptxWriter {
    private struct Box {
        var lines: [PDFTextReader.Line]
        var segment: Int?
        var minX: Double
        var maxX: Double
    }

    private static let office = "http://schemas.openxmlformats.org"
    private static let unitsPerPoint = 12_700.0

    static func write(_ job: ConversionJob) throws -> (Data, [ConversionNotice]) {
        let source = try PDFSource.open(job.input, limits: job.limits, readsText: true, password: job.password)
        guard let first = source.page(at: 0) else { throw CodedError(.inputDamaged) }
        let paper = size(first)
        guard paper.width >= 1, paper.height >= 1, paper.width.isFinite, paper.height.isFinite else { throw CodedError(.inputDamaged) }
        // The format allows sides from 1 to 56 inches.
        let zoom = min(max(1, 72 / min(paper.width, paper.height)), 4_032 / max(paper.width, paper.height))
        let slide = CGSize(width: min(max(paper.width * zoom, 72), 4_032), height: min(max(paper.height * zoom, 72), 4_032))
        var zip = ZipWriter()
        var (images, pictures) = (0, 0)
        for index in 0..<source.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = source.page(at: index) else { throw CodedError(.inputDamaged) }
                let size = size(page)
                guard size.width >= 1, size.height >= 1, size.width.isFinite, size.height.isFinite else { throw CodedError(.inputDamaged) }
                let scale = min(slide.width / size.width, slide.height / size.height)
                let origin = CGPoint(x: (slide.width - size.width * scale) / 2, y: (slide.height - size.height * scale) / 2)
                let lines = PDFTextReader.lines(page)
                let count = PDFSource.imageCount(page)
                let letters = lines.reduce(0) { $0 + $1.spans.plainText.count }
                let isScan = letters == 0 || letters < 5 && (count > 0 || !page.annotations.isEmpty)
                var content = ""
                // Positions on a turned page do not follow the lines of its text.
                let isPicture = isScan || page.rotation % 360 != 0
                if isPicture {
                    pictures += 1
                    try zip.add("ppt/media/image\(index + 1).jpg", picture(page), isStored: true)
                    content = "<p:pic><p:nvPicPr><p:cNvPr id=\"2\" name=\"\"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed=\"image\"/><a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr>\(place(CGRect(origin: origin, size: CGSize(width: size.width * scale, height: size.height * scale))))<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:pic>"
                } else {
                    images += count
                    let box = page.bounds(for: .cropBox)
                    for (number, part) in boxes(lines).enumerated() {
                        let top = part.lines.map(\.maxY).max() ?? 0, bottom = part.lines.map(\.minY).min() ?? 0
                        // Another font can be wider, and some programs break lines at the edge of the box.
                        let reserve = 0.1 * (part.maxX - part.minX) + (part.lines.first?.size ?? 0)
                        let frame = CGRect(
                            x: origin.x + (part.minX - box.minX) * scale, y: origin.y + (box.maxY - top) * scale,
                            width: max(1, (part.maxX - part.minX + reserve) * scale), height: max(1, (top - bottom) * scale))
                        content += shape(part, frame, scale, id: number + 2)
                    }
                }
                try zip.add("ppt/slides/slide\(index + 1).xml", XMLTree.header + "<p:sld \(spaces)>\(tree(content))</p:sld>")
                try zip.add("ppt/slides/_rels/slide\(index + 1).xml.rels", relations(
                    [("layout", "slideLayout", "../slideLayouts/slideLayout1.xml")] + (isPicture ? [("image", "image", "../media/image\(index + 1).jpg")] : [])))
            }
            job.progress(0.9 * Double(index + 1) / Double(source.pageCount))
        }
        try frame(&zip, count: source.pageCount, slide)
        var notices: [ConversionNotice] = [.layoutSimplified]
        if pictures > 0 { notices.append(.pagesAsPictures(pictures)) }
        if images > 0 { notices.append(.imagesDropped(images)) }
        return (zip.finish(), notices)
    }

    private static func size(_ page: PDFPage) -> CGSize {
        let size = page.bounds(for: .cropBox).size
        return page.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    private static func picture(_ page: PDFPage) throws -> Data {
        let image = try PDFSource.render(page, dotsPerInch: 150, maximumPixels: 8_000_000)
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, Image.type(.jpg) as CFString, 1, nil) else { throw CodedError(.conversionFailed) }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw CodedError(.conversionFailed) }
        return data as Data
    }

    /// Lines of one paragraph share a box, so that they can be edited together.
    private static func boxes(_ lines: [PDFTextReader.Line]) -> [Box] {
        var result: [Box] = []
        for line in lines {
            guard line.segments.count == 1 else {
                for (index, segment) in line.segments.enumerated() {
                    result.append(Box(lines: [line], segment: index, minX: segment.minX, maxX: segment.maxX))
                }
                continue
            }
            if let last = result.last, last.segment == nil, let above = last.lines.last, abs(above.size - line.size) < 0.5,
               abs(last.minX - line.minX) < line.size, above.minY > line.minY, above.minY - line.maxY < 0.6 * line.size {
                result[result.count - 1].lines.append(line)
                result[result.count - 1].minX = min(last.minX, line.minX)
                result[result.count - 1].maxX = max(last.maxX, line.maxX)
            } else { result.append(Box(lines: [line], minX: line.minX, maxX: line.maxX)) }
        }
        return result
    }

    private static func shape(_ box: Box, _ frame: CGRect, _ scale: Double, id: Int) -> String {
        let paragraphs = box.lines.map { line in
            let points = min(max(line.size * scale, 1), 4_000)
            let spans = box.segment.map { line.segments[$0].spans } ?? line.spans
            return "<a:p>" + spans.map { span in
                "<a:r><a:rPr lang=\"en-US\" sz=\"\(Int((points * 100).rounded()))\"\(span.isBold ? " b=\"1\"" : "")\(span.isItalic ? " i=\"1\"" : "")/><a:t>\(XMLTree.escape(span.text))</a:t></a:r>"
            }.joined() + "</a:p>"
        }.joined()
        return "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"\"/><p:cNvSpPr txBox=\"1\"/><p:nvPr/></p:nvSpPr><p:spPr>\(place(frame))<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:noFill/></p:spPr><p:txBody><a:bodyPr wrap=\"none\" lIns=\"0\" tIns=\"0\" rIns=\"0\" bIns=\"0\"/><a:lstStyle/>\(paragraphs)</p:txBody></p:sp>"
    }

    private static func place(_ frame: CGRect) -> String {
        // Damaged pages can name places far outside of the paper.
        func units(_ value: Double) -> Int { Int((min(max(value, -50_000), 50_000) * unitsPerPoint).rounded()) }
        return "<a:xfrm><a:off x=\"\(units(frame.minX))\" y=\"\(units(frame.minY))\"/><a:ext cx=\"\(units(frame.width))\" cy=\"\(units(frame.height))\"/></a:xfrm>"
    }

    // MARK: Fixed parts

    private static let spaces = "xmlns:a=\"\(office)/drawingml/2006/main\" xmlns:r=\"\(office)/officeDocument/2006/relationships\" xmlns:p=\"\(office)/presentationml/2006/main\""

    private static func tree(_ content: String, background: String = "") -> String {
        "<p:cSld>\(background)<p:spTree><p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>\(content)</p:spTree></p:cSld>"
    }

    private static func relations(_ list: [(id: String, kind: String, target: String)]) -> String {
        XMLTree.header + "<Relationships xmlns=\"\(office)/package/2006/relationships\">" + list.map {
            "<Relationship Id=\"\($0.id)\" Type=\"\(office)/officeDocument/2006/relationships/\($0.kind)\" Target=\"\($0.target)\"/>"
        }.joined() + "</Relationships>"
    }

    private static func frame(_ zip: inout ZipWriter, count: Int, _ slide: CGSize) throws {
        let kind = "application/vnd.openxmlformats-officedocument.presentationml"
        let numbers = 1...count
        let parts = [("presentation", "presentation.main"), ("slideMasters/slideMaster1", "slideMaster"), ("slideLayouts/slideLayout1", "slideLayout")]
            + numbers.map { ("slides/slide\($0)", "slide") }
        try zip.add("[Content_Types].xml", XMLTree.header + "<Types xmlns=\"\(office)/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Default Extension=\"jpg\" ContentType=\"image/jpeg\"/><Override PartName=\"/ppt/theme/theme1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.theme+xml\"/>"
            + parts.map { "<Override PartName=\"/ppt/\($0.0).xml\" ContentType=\"\(kind).\($0.1)+xml\"/>" }.joined() + "</Types>")
        try zip.add("_rels/.rels", relations([("main", "officeDocument", "ppt/presentation.xml")]))
        try zip.add("ppt/_rels/presentation.xml.rels", relations(
            [("master", "slideMaster", "slideMasters/slideMaster1.xml"), ("theme", "theme", "theme/theme1.xml")]
                + numbers.map { ("slide\($0)", "slide", "slides/slide\($0).xml") }))
        let (width, height) = (Int(slide.width * unitsPerPoint), Int(slide.height * unitsPerPoint))
        try zip.add("ppt/presentation.xml", XMLTree.header + "<p:presentation \(spaces)><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"master\"/></p:sldMasterIdLst><p:sldIdLst>"
            + numbers.map { "<p:sldId id=\"\($0 + 255)\" r:id=\"slide\($0)\"/>" }.joined()
            + "</p:sldIdLst><p:sldSz cx=\"\(width)\" cy=\"\(height)\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>")
        let white = "<p:bg><p:bgPr><a:solidFill><a:schemeClr val=\"bg1\"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>"
        try zip.add("ppt/slideMasters/slideMaster1.xml", XMLTree.header + "<p:sldMaster \(spaces)>\(tree("", background: white))<p:clrMap bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\" accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\" accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\"/><p:sldLayoutIdLst><p:sldLayoutId id=\"2147483649\" r:id=\"layout\"/></p:sldLayoutIdLst></p:sldMaster>")
        try zip.add("ppt/slideMasters/_rels/slideMaster1.xml.rels", relations(
            [("layout", "slideLayout", "../slideLayouts/slideLayout1.xml"), ("theme", "theme", "../theme/theme1.xml")]))
        try zip.add("ppt/slideLayouts/slideLayout1.xml", XMLTree.header + "<p:sldLayout \(spaces) type=\"blank\">\(tree(""))</p:sldLayout>")
        try zip.add("ppt/slideLayouts/_rels/slideLayout1.xml.rels", relations([("master", "slideMaster", "../slideMasters/slideMaster1.xml")]))
        let colors = [("dk1", "000000"), ("lt1", "FFFFFF"), ("dk2", "44546A"), ("lt2", "E7E6E6"), ("accent1", "4472C4"), ("accent2", "ED7D31"),
                      ("accent3", "A5A5A5"), ("accent4", "FFC000"), ("accent5", "5B9BD5"), ("accent6", "70AD47"), ("hlink", "0563C1"), ("folHlink", "954F72")]
        let font = "<a:latin typeface=\"Arial\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/>"
        let fill = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>"
        let line = "<a:ln w=\"6350\">\(fill)</a:ln>", effect = "<a:effectStyle><a:effectLst/></a:effectStyle>"
        func three(_ text: String) -> String { text + text + text }
        try zip.add("ppt/theme/theme1.xml", XMLTree.header + "<a:theme xmlns:a=\"\(office)/drawingml/2006/main\" name=\"Plain\"><a:themeElements><a:clrScheme name=\"Plain\">"
            + colors.map { "<a:\($0.0)><a:srgbClr val=\"\($0.1)\"/></a:\($0.0)>" }.joined()
            + "</a:clrScheme><a:fontScheme name=\"Plain\"><a:majorFont>\(font)</a:majorFont><a:minorFont>\(font)</a:minorFont></a:fontScheme><a:fmtScheme name=\"Plain\"><a:fillStyleLst>\(three(fill))</a:fillStyleLst><a:lnStyleLst>\(three(line))</a:lnStyleLst><a:effectStyleLst>\(three(effect))</a:effectStyleLst><a:bgFillStyleLst>\(three(fill))</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>")
    }
}
