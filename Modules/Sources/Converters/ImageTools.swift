import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import ToolPlan

/// Tools that change pixels. Every result is drawn and encoded again, never patched.
enum ImageTools {
    private static let pointsPerInch = 72.0

    static func apply(_ job: ToolJob) async throws -> Conversion {
        switch job.plan {
        case .edit, .crop, .annotate, .frame: try await single(job)
        case .redact: try await single(job, keepsDetails: false)
        case .collage(let style): try await collage(job, style)
        case .compress(let compression): try await compress(job, compression)
        case .imagesToPDF(let paper): try writePDF(job, paper)
        default: throw CodedError(.conversionUnsupported)
        }
    }

    static func verify(_ conversion: Conversion, for job: ToolJob) throws {
        guard let output = conversion.outputs.first, conversion.outputs.count == 1 else { throw CodedError(.outputInvalid) }
        if job.output == .pdf {
            guard let document = CGPDFDocument(output as CFURL), document.numberOfPages >= job.inputs.count,
                  document.page(at: document.numberOfPages) != nil else { throw CodedError(.outputInvalid) }
            return
        }
        let source = try Image.source(output, failure: .outputInvalid)
        _ = try Image(source, at: 0, failure: .outputInvalid)
        guard CGImageSourceGetType(source) as String? == Image.type(job.output),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw CodedError(.outputInvalid) }
    }

    // MARK: One picture

    private struct Picture {
        let image: CGImage
        let header: Image
        let count: Int
    }

    /// Decodes the first picture the right way up, so plans and pixels share one coordinate system.
    private static func open(_ input: ToolJob.Input, _ job: ToolJob) throws -> Picture {
        let (source, header) = try ImageConverter.open(job.conversion(input))
        let image = try header.render(source, orientation: header.orientation, isOpaque: !header.hasAlpha, isDeep: false)
        return Picture(image: image, header: header, count: CGImageSourceGetCount(source))
    }

    private static func single(_ job: ToolJob, keepsDetails: Bool = true) async throws -> Conversion {
        let picture = try open(try job.first(), job)
        let result = try PlanRenderer.apply(job.plan, to: picture.image)
        try Task.checkCancellation()
        var notices: [ConversionNotice] = []
        if job.output == .jpg || job.output == .bmp, picture.header.hasAlpha { notices.append(.transparencyFilled) }
        if picture.count > 1 { notices.append(.onlyFirstImage) }
        if keepsDetails { notices += details(picture.header, job.output) }
        try await write(result, to: job.outputURL(), as: job.output, details: keepsDetails ? picture.header.properties : [:])
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    private static func write(
        _ image: CGImage, to url: URL, as format: FileFormat, details: [CFString: Any] = [:],
        quality: Double = ImageConverter.quality
    ) async throws {
        // Only descriptions travel. Sizes, small previews and depth maps of the source would no longer fit.
        var properties = details.filter {
            [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary,
             kCGImagePropertyTIFFDictionary, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight].contains($0.key)
        }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            for key in [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifMakerNote] {
                exif[key] = nil
            }
            properties[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImageDestinationLossyCompressionQuality] = Image.quality(quality, for: format)
        let isOpaque = format == .jpg || format == .bmp
        let content = isOpaque && ![.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo)
            ? try PlanRenderer.draw(width: image.width, height: image.height, like: image, isOpaque: true, background: .white) {
                $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            } : image
        try await Image.save(content, properties, to: url, as: format)
    }

    // MARK: Compress

    private static func compress(_ job: ToolJob, _ compression: Compression) async throws -> Conversion {
        let input = try job.first()
        let picture = try open(input, job)
        let before = try size(input.url)
        let url = job.outputURL()
        func attempt(_ image: CGImage, _ quality: Double) async throws -> Int64 {
            try Task.checkCancellation()
            try await write(image, to: url, as: job.output, details: picture.header.properties, quality: quality)
            return try size(url)
        }
        switch compression {
        case .quality(let quality): _ = try await attempt(picture.image, quality)
        case .targetBytes(let target):
            var image = picture.image
            while try await attempt(image, 0.3) > target {
                let next = (width: image.width * 3 / 4, height: image.height * 3 / 4)
                guard min(next.width, next.height) >= 16 else { throw CodedError(.compressionTargetUnreachable) }
                let source = image
                image = try PlanRenderer.draw(width: next.width, height: next.height, like: source, isOpaque: PlanRenderer.isOpaque(source)) {
                    $0.draw(source, in: CGRect(x: 0, y: 0, width: next.width, height: next.height))
                }
            }
            // The best quality that still fits. 0.3 is known to fit.
            var (low, high) = (0.3, 0.95)
            for step in 1...6 {
                let middle = (low + high) / 2
                if try await attempt(image, middle) <= target { low = middle } else { high = middle }
                job.progress(Double(step) / 7)
            }
            guard try await attempt(image, low) <= target else { throw CodedError(.compressionTargetUnreachable) }
        }
        guard try size(url) < before else { throw CodedError(.compressionNoGain) }
        var notices: [ConversionNotice] = []
        if job.output == .jpg, picture.header.hasAlpha { notices.append(.transparencyFilled) }
        if picture.count > 1 { notices.append(.onlyFirstImage) }
        notices += details(picture.header, job.output)
        return Conversion(outputs: [url], notices: notices)
    }

    private static func details(_ header: Image, _ output: FileFormat) -> [ConversionNotice] {
        if output == .webp { return header.hasDetails ? [.metadataDropped] : [] }
        return output != .bmp && header.properties[kCGImagePropertyGPSDictionary] != nil ? [.containsLocation] : []
    }

    static func size(_ url: URL) throws -> Int64 { try FileAccess.open(url, maximumBytes: .max).byteCount }

    // MARK: Several pictures

    private static func collage(_ job: ToolJob, _ style: CollageStyle) async throws -> Conversion {
        let result = try PlanRenderer.collage(style, count: job.inputs.count) { index, cell in
            try Task.checkCancellation()
            let (source, header) = try ImageConverter.open(job.conversion(job.inputs[index]))
            guard let picture = CGImageSourceCreateThumbnailAtIndex(source, header.index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: cell,
            ] as CFDictionary) else { throw CodedError(.inputDamaged) }
            job.progress(Double(index + 1) / Double(job.inputs.count + 1))
            return picture
        }
        try await write(result, to: job.outputURL(), as: job.output)
        return Conversion(outputs: [job.outputURL()])
    }

    private static func writePDF(_ job: ToolJob, _ paper: PagePaper) throws -> Conversion {
        guard let context = CGContext(job.outputURL() as CFURL, mediaBox: nil, nil) else { throw CodedError(.conversionFailed) }
        var pages = 0
        for (done, input) in job.inputs.enumerated() {
            let (source, first) = try ImageConverter.open(job.conversion(input))
            let indices = input.format == .tiff ? Array(0..<CGImageSourceGetCount(source)) : [first.index]
            pages += indices.count
            guard pages <= job.limits.pdfPages else { throw CodedError(.inputTooManyPages) }
            for index in indices {
                try Task.checkCancellation()
                try autoreleasepool {
                    let header = try Image(source, at: index, failure: .inputDamaged)
                    try ImageConverter.checkPixels(header.width, header.height, job.limits)
                    guard let picture = CGImageSourceCreateImageAtIndex(source, index, nil) else { throw CodedError(.inputDamaged) }
                    let size = header.uprightSize
                    var (box, scale, origin) = layout(size, paper, dotsPerInch: header.dotsPerInch)
                    context.beginPage(mediaBox: &box)
                    context.translateBy(x: origin.x, y: origin.y)
                    context.scaleBy(x: scale, y: scale)
                    context.concatenate(header.uprightTransform)
                    context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
                    context.endPage()
                }
            }
            job.progress(Double(done + 1) / Double(job.inputs.count))
        }
        context.closePDF()
        return Conversion(outputs: [job.outputURL()])
    }

    private static func layout(_ size: CGSize, _ paper: PagePaper, dotsPerInch: Double) -> (CGRect, Double, CGPoint) {
        guard paper != .fitImage else {
            let scale = min(pointsPerInch / dotsPerInch, 14_400 / max(size.width, size.height))
            return (CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale), scale, .zero)
        }
        let portrait = paper == .a4 ? CGSize(width: 595, height: 842) : CGSize(width: 612, height: 792)
        let page = size.width > size.height ? CGSize(width: portrait.height, height: portrait.width) : portrait
        let margin = 24.0
        let scale = min((page.width - 2 * margin) / size.width, (page.height - 2 * margin) / size.height)
        let origin = CGPoint(x: (page.width - size.width * scale) / 2, y: (page.height - size.height * scale) / 2)
        return (CGRect(origin: .zero, size: page), scale, origin)
    }
}
