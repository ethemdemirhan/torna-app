import AppKit
import FileSecurity
import Foundation
import ImageIO
import Observability
import PDFKit

/// The format of Pages is not public. Only the preview that Pages itself puts into the file is used.
public struct PagesConverter: Converter {
    public var component: LogComponent { .document }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        input == .pages && FormatCatalog.outputs(for: .pages).contains(output)
    }

    private enum Preview { case document(PDFDocument), picture(CGImage) }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let output = job.outputURL()
        switch try Self.preview(job.input, job.limits) {
        case .document(let document):
            if job.output == .pdf {
                guard document.write(to: output) else { throw CodedError(.conversionFailed) }
                return Conversion(outputs: [output], notices: [.previewOnly])
            }
            guard let page = document.page(at: 0) else { throw CodedError(.inputDamaged) }
            let picture = try PDFSource.render(page, dotsPerInch: 150, maximumPixels: 20_000_000)
            try await Image.save(picture, [kCGImageDestinationLossyCompressionQuality: job.quality], to: output, as: job.output)
        case .picture(let picture):
            if job.output == .pdf {
                // As large as a sheet of A4.
                let scale = 842 / Double(max(picture.width, picture.height))
                var box = CGRect(x: 0, y: 0, width: Double(picture.width) * scale, height: Double(picture.height) * scale)
                guard let context = CGContext(output as CFURL, mediaBox: &box, nil) else { throw CodedError(.conversionFailed) }
                context.beginPDFPage(nil)
                context.draw(picture, in: box)
                context.endPDFPage()
                context.closePDF()
            } else {
                try await Image.save(picture, [kCGImageDestinationLossyCompressionQuality: job.quality], to: output, as: job.output)
            }
        }
        return Conversion(outputs: [output], notices: [.previewOnly])
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        if job.output == .pdf {
            guard CGPDFDocument(output as CFURL)?.numberOfPages ?? 0 > 0 else { throw CodedError(.outputInvalid) }
        } else {
            guard CGImageSourceGetStatusAtIndex(try Image.source(output, failure: .outputInvalid), 0) == .statusComplete
            else { throw CodedError(.outputInvalid) }
        }
    }

    private static func preview(_ url: URL, _ limits: Limits) throws -> Preview {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let archive = try ZipArchive(handle, limits: limits)
        if let data = try archive.read("QuickLook/Preview.pdf") {
            guard let document = PDFDocument(data: data), document.pageCount > 0 else { throw CodedError(.inputDamaged) }
            guard document.pageCount <= limits.pdfPages else { throw CodedError(.inputTooManyPages) }
            return .document(document)
        }
        for name in ["preview.jpg", "QuickLook/Thumbnail.jpg", "preview-web.jpg"] {
            guard let data = try archive.read(name) else { continue }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetType(source) as String? == Image.type(.jpg)
            else { throw CodedError(.inputDamaged) }
            let header = try Image(source, at: 0, failure: .inputDamaged)
            try ImageConverter.checkPixels(header.width, header.height, limits)
            guard let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CodedError(.inputDamaged) }
            return .picture(picture)
        }
        throw CodedError(.previewUnavailable)
    }

    static func render(_ job: ConversionJob) throws -> CGImage {
        switch try preview(job.input, job.limits) {
        case .picture(let picture): return picture
        case .document(let document):
            guard let page = document.page(at: 0) else { throw CodedError(.inputDamaged) }
            return try PDFSource.render(page, dotsPerInch: 100, maximumPixels: 1_000_000)
        }
    }
}
