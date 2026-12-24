import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import PDFKit
import ToolPlan
import Vision

/// Reads and changes descriptions of a file, and reads QR codes.
enum MetadataTools {
    private static let maximumValueLength = 2_000

    static func read(_ job: ToolJob) throws -> ToolReport {
        let input = try job.first()
        return input.format == .pdf ? try readPDF(input, job) : try readImage(input, job)
    }

    static func write(_ job: ToolJob, _ change: MetadataChange) async throws -> Conversion {
        try job.first().format == .pdf ? try writePDF(job, change) : try await writeImage(job, change)
    }

    static func verify(_ conversion: Conversion, for job: ToolJob, _ change: MetadataChange) throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        let result = ToolJob(
            plan: .readMetadata, inputs: [.init(url: output, format: job.output)], output: job.output, folder: job.folder,
            limits: job.limits)
        let report: ToolReport
        do { report = try read(result) } catch { throw CodedError(.outputInvalid) }
        guard !((change.removesAll || change.removesLocation) && report.hasLocation),
              change.values.allSatisfy({ (report.fields[$0.key] ?? "") == $0.value.trimmed }) else { throw CodedError(.outputInvalid) }
    }

    // MARK: Pictures

    /// Files repeat most texts in two places. Both are read, and both are written, so that a removed
    /// text does not live on in the other one.
    private static var imageFields: [MetadataField: [(dictionary: CFString, key: CFString)]] { [
        .title: [(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCObjectName)],
        .author: [(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCByline),
                  (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist)],
        .description: [(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract),
                       (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription)],
        .copyright: [(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCopyrightNotice),
                     (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright)],
        .keywords: [(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCKeywords)],
    ] }

    private static func readImage(_ input: ToolJob.Input, _ job: ToolJob) throws -> ToolReport {
        let (source, header) = try ImageConverter.open(job.conversion(input))
        let tags = CGImageSourceCopyMetadataAtIndex(source, header.index, nil)
        var entries: [ToolReport.Entry] = []
        for (key, value) in header.properties.sorted(by: { ($0.key as String) < ($1.key as String) }) {
            if let group = value as? [String: Any] {
                let name = (key as String).trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
                for (inner, value) in group.sorted(by: { $0.key < $1.key }) {
                    entries.append(.init(name: "\(name) · \(inner)", value: text(value)))
                }
            } else { entries.append(.init(name: key as String, value: text(value))) }
        }
        // XMP tags, some of which the list above leaves out, such as the author of a JPEG.
        for tag in (tags.flatMap(CGImageMetadataCopyTags) as? [CGImageMetadataTag]) ?? [] {
            guard let name = CGImageMetadataTagCopyName(tag) as String?, !entries.contains(where: { $0.name.hasSuffix("· \(name)") }),
                  let value = tagText(tag) else { continue }
            entries.append(.init(name: "\(CGImageMetadataTagCopyPrefix(tag) as String? ?? "XMP") · \(name)", value: value))
        }
        return ToolReport(
            entries: entries, fields: readFields(header.properties, tags),
            hasLocation: header.properties[kCGImagePropertyGPSDictionary] != nil)
    }

    private static func readFields(_ properties: [CFString: Any], _ tags: CGImageMetadata?) -> [MetadataField: String] {
        var fields: [MetadataField: String] = [:]
        for (field, places) in imageFields {
            for place in places where fields[field] == nil {
                if let value = (properties[place.dictionary] as? [CFString: Any])?[place.key] {
                    fields[field] = text(value)
                } else if let tags, let tag = CGImageMetadataCopyTagMatchingImageProperty(tags, place.dictionary, place.key) {
                    fields[field] = tagText(tag)
                }
            }
        }
        return fields
    }

    /// Lists and translations hold further tags. Structures, such as an edit history, are shown in short.
    private static func tagText(_ tag: CGImageMetadataTag, depth: Int = 0) -> String? {
        guard depth < 4, let value = CGImageMetadataTagCopyValue(tag) else { return nil }
        let inner: [CGImageMetadataTag]? = (value as? [CGImageMetadataTag])
            ?? (value as? [String: CGImageMetadataTag])?.sorted { $0.key < $1.key }.map(\.value)
        guard let inner else { return text(value) }
        return String(inner.prefix(100).compactMap { tagText($0, depth: depth + 1) }.joined(separator: ", ").prefix(maximumValueLength))
    }

    private static func text(_ value: Any) -> String {
        let text = (value as? [Any])?.map { String(describing: $0) }.joined(separator: ", ") ?? String(describing: value)
        return String(text.prefix(maximumValueLength))
    }

    private static func writeImage(_ job: ToolJob, _ change: MetadataChange) async throws -> Conversion {
        let input = try job.first()
        guard input.format != .bmp else { throw CodedError(.metadataUnsupported) }
        let (source, header) = try ImageConverter.open(job.conversion(input))
        let count = CGImageSourceGetCount(source)
        // Decoded and encoded again: only then is it certain that no hidden block of the source survives.
        let image = try header.render(source, orientation: header.orientation, isOpaque: !header.hasAlpha, isDeep: header.depth > 8 && input.format != .jpg)
        var properties: [CFString: Any] = [:]
        if !change.removesAll {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary,
                        kCGImagePropertyTIFFDictionary, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
                properties[key] = header.properties[key]
            }
        }
        if change.removesLocation { properties[kCGImagePropertyGPSDictionary] = nil }
        // The XMP block is not copied. Texts that only it holds are written again.
        let kept = change.removesAll ? [:] : readFields(header.properties, CGImageSourceCopyMetadataAtIndex(source, header.index, nil))
        for (field, value) in kept.merging(change.values, uniquingKeysWith: { $1 }) {
            for place in imageFields[field] ?? [] {
                var group = properties[place.dictionary] as? [CFString: Any] ?? [:]
                let value = stored(value, for: field)
                // A photo can have several authors, so this one place holds a list.
                group[place.key] = place.key == kCGImagePropertyIPTCByline ? value.map { [$0] } : value
                properties[place.dictionary] = group.isEmpty ? nil : group
            }
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImageDestinationLossyCompressionQuality] = 0.95
        try await Image.write(to: job.outputURL(), as: job.output) { CGImageDestinationAddImage($0, image, properties as CFDictionary) }
        return Conversion(outputs: [job.outputURL()], notices: count > 1 ? [.onlyFirstImage] : [])
    }

    /// Keywords are a list in the file and one line in the interface. An empty text removes the field.
    private static func stored(_ value: String, for field: MetadataField) -> Any? {
        let value = value.trimmed
        guard !value.isEmpty else { return nil }
        guard field == .keywords else { return value }
        return value.split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty }
    }

    // MARK: PDF

    private static var pdfFields: [MetadataField: PDFDocumentAttribute] { [
        .title: .titleAttribute, .author: .authorAttribute, .description: .subjectAttribute, .keywords: .keywordsAttribute,
    ] }

    private static func readPDF(_ input: ToolJob.Input, _ job: ToolJob) throws -> ToolReport {
        let document = try PDFSource.open(input.url, limits: job.limits, readsText: false, password: job.password)
        let attributes = document.documentAttributes ?? [:]
        let entries = attributes.map { ToolReport.Entry(name: String(describing: $0.key), value: text($0.value)) }
        var fields: [MetadataField: String] = [:]
        for (field, key) in pdfFields { fields[field] = attributes[key].map(text) }
        return ToolReport(entries: entries.sorted { $0.name < $1.name }, fields: fields)
    }

    private static func writePDF(_ job: ToolJob, _ change: MetadataChange) throws -> Conversion {
        guard change.values[.copyright] == nil else { throw CodedError(.metadataUnsupported) }
        let document = try PDFSource.open(try job.first().url, limits: job.limits, readsText: false, password: job.password)
        guard document.allowsDocumentChanges else { throw CodedError(.inputProtected) }
        // A new document takes over the pages but none of the descriptions of the old one.
        let result = PDFDocument()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index)?.copy() as? PDFPage else { throw CodedError(.inputDamaged) }
            result.insert(page, at: index)
        }
        var attributes = change.removesAll ? [:] : document.documentAttributes ?? [:]
        for (field, value) in change.values {
            guard let key = pdfFields[field] else { continue }
            attributes[key] = stored(value, for: field)
        }
        result.documentAttributes = attributes
        guard result.write(to: job.outputURL()) else { throw CodedError(.conversionFailed) }
        var notices: [ConversionNotice] = document.isEncrypted ? [.passwordRemoved] : []
        if (document.outlineRoot?.numberOfChildren ?? 0) > 0 { notices.append(.bookmarksDropped) }
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    // MARK: QR codes

    static func readCodes(_ job: ToolJob) throws -> ToolReport {
        let (source, header) = try ImageConverter.open(job.conversion(try job.first()))
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, header.index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4_000,
        ] as CFDictionary) else { throw CodedError(.inputDamaged) }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr, .microQR]
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { throw CodedError(.conversionFailed) }
        let texts = (request.results ?? []).compactMap(\.payloadStringValue)
        guard !texts.isEmpty else { throw CodedError(.qrNotFound) }
        return ToolReport(entries: texts.map { .init(name: "QR", value: String($0.prefix(10_000))) })
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
