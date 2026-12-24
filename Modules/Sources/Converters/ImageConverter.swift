import CoreGraphics
import CoreImage
import FileSecurity
import Foundation
import ImageIO
import Observability

public struct ImageConverter: Converter {
    static let quality = 0.9
    private static let formats: Set<FileFormat> = [.jpg, .png, .heic, .tiff, .bmp, .webp, .avif, .gif]
    public var component: LogComponent { .image }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        Self.formats.contains(input) && FormatCatalog.outputs(for: input).contains(output) && (Self.formats.contains(output) || output == .pdf)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let (source, first) = try Self.open(job)
        let count = CGImageSourceGetCount(source)
        var notices: [ConversionNotice] = []
        if job.output == .pdf {
            // TIFF is the only one of these formats that is used for documents with pages.
            let indices = job.inputFormat == .tiff ? Array(0..<count) : [first.index]
            guard indices.count <= job.limits.pdfPages else { throw CodedError(.inputTooManyPages) }
            try writePDF(source, indices: indices, job: job)
            if indices.count < count { notices.append(.onlyFirstImage) }
        } else {
            if try await write(first, source: source, job: job) { notices.append(.transparencyFilled) }
            if count > 1 { notices.append(.onlyFirstImage) }
        }
        if first.hasDetails, [.bmp, .webp, .pdf].contains(job.output) {
            notices.append(.metadataDropped)
        } else if first.properties[kCGImagePropertyGPSDictionary] != nil {
            notices.append(.containsLocation)
        }
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    static func open(_ job: ConversionJob) throws -> (source: CGImageSource, first: Image) {
        // The header is checked before any pixel is decoded.
        if job.inputFormat == .png {
            let header = try PNGStructure.readHeader(job.input)
            try checkPixels(header.width, header.height, job.limits)
        }
        let source = try Image.source(job.input, failure: .inputDamaged)
        let first = try Image(source, at: CGImageSourceGetPrimaryImageIndex(source), failure: .inputDamaged)
        try checkPixels(first.width, first.height, job.limits)
        try ImageStructure.check(job.input, format: job.inputFormat)
        guard CGImageSourceGetStatusAtIndex(source, first.index) == .statusComplete
        else { throw CodedError(.inputDamaged) }
        return (source, first)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        if job.output == .pdf {
            guard let document = CGPDFDocument(output as CFURL), document.numberOfPages > 0, document.page(at: 1) != nil
            else { throw CodedError(.outputInvalid) }
            return
        }
        let source = try Image.source(job.input, failure: .outputInvalid)
        let expected = try Image(source, at: CGImageSourceGetPrimaryImageIndex(source), failure: .outputInvalid)
        let isTurned = expected.orientation.rawValue >= 5 && Self.needsUpright(job.output)
        let resultSource = try Image.source(output, failure: .outputInvalid)
        let result = try Image(resultSource, at: 0, failure: .outputInvalid)
        guard CGImageSourceGetType(resultSource) as String? == Image.type(job.output),
              CGImageSourceGetStatusAtIndex(resultSource, 0) == .statusComplete,
              result.width == (isTurned ? expected.height : expected.width),
              result.height == (isTurned ? expected.width : expected.height) else { throw CodedError(.outputInvalid) }
    }

    /// BMP and our WEBP cannot store a rotation, and many programs ignore the one in a PNG or AVIF.
    private static func needsUpright(_ format: FileFormat) -> Bool { [.png, .bmp, .webp, .avif].contains(format) }

    static func checkPixels(_ width: Int, _ height: Int, _ limits: Limits) throws {
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= limits.imagePixels else { throw CodedError(.inputTooManyPixels) }
    }

    /// Returns true when transparent areas were filled.
    private func write(_ image: Image, source: CGImageSource, job: ConversionJob) async throws -> Bool {
        let isOpaque = job.output == .jpg || job.output == .bmp
        let fills = isOpaque && image.hasAlpha
        let turns = Self.needsUpright(job.output) && image.orientation != .up
        let quality: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: job.quality]
        guard fills || turns || job.output == .webp || (job.output != .jpg && !image.isSimpleColour) else {
            // Copies metadata and colour profile unchanged.
            try await Image.write(to: job.outputURL(), as: job.output) {
                CGImageDestinationAddImageFromSource($0, source, image.index, quality as CFDictionary)
            }
            return false
        }
        var properties = image.properties.merging(quality) { _, new in new }
        if turns {
            properties[kCGImagePropertyOrientation] = 1
            var details = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            details?[kCGImagePropertyTIFFOrientation] = 1
            properties[kCGImagePropertyTIFFDictionary] = details
        }
        let isDeep = image.depth > 8 && ![.jpg, .bmp, .webp].contains(job.output)
            && image.width * image.height <= job.limits.imagePixels / 2
        let result = try image.render(
            source, orientation: turns ? image.orientation : .up, isOpaque: !image.hasAlpha || isOpaque, isDeep: isDeep)
        try await Image.save(result, properties, to: job.outputURL(), as: job.output)
        return fills
    }

    private func writePDF(_ source: CGImageSource, indices: [Int], job: ConversionJob) throws {
        guard let context = CGContext(job.outputURL() as CFURL, mediaBox: nil, nil)
        else { throw CodedError(.conversionFailed) }
        for (done, index) in indices.enumerated() {
            try Task.checkCancellation()
            let image = try Image(source, at: index, failure: .inputDamaged)
            try Self.checkPixels(image.width, image.height, job.limits)
            try autoreleasepool {
                guard let picture = CGImageSourceCreateImageAtIndex(source, index, nil)
                else { throw CodedError(.inputDamaged) }
                let upright = image.uprightSize
                // One point per pixel at 72 dpi. PDF pages may not be longer than 14,400 points.
                let scale = min(72 / image.dotsPerInch, 14_400 / max(upright.width, upright.height))
                var box = CGRect(x: 0, y: 0, width: upright.width * scale, height: upright.height * scale)
                context.beginPage(mediaBox: &box)
                context.scaleBy(x: scale, y: scale)
                context.concatenate(image.uprightTransform)
                context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
                context.endPage()
            }
            job.progress(Double(done + 1) / Double(indices.count))
        }
        context.closePDF()
    }
}

/// One image of a source, described by its header only.
struct Image {
    let index: Int
    let width: Int
    let height: Int
    let properties: [CFString: Any]

    static func source(_ url: URL, failure: ErrorCode) throws -> CGImageSource {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options), CGImageSourceGetCount(source) > 0
        else { throw CodedError(failure) }
        return source
    }

    static func type(_ format: FileFormat) -> String {
        switch format {
        case .png: "public.png"
        case .heic: "public.heic"
        case .tiff: "public.tiff"
        case .bmp: "com.microsoft.bmp"
        case .webp: "org.webmproject.webp"
        case .avif: "public.avif"
        case .gif: "com.compuserve.gif"
        default: "public.jpeg"
        }
    }

    /// The system writes no AVIF file at all with the quality 1.
    static func quality(_ value: Double, for format: FileFormat) -> Double { format == .avif ? min(value, 0.98) : value }

    /// The properties are those of ImageIO. WEBP takes only the quality.
    static func save(_ image: CGImage, _ properties: [CFString: Any], to url: URL, as format: FileFormat) async throws {
        guard format == .webp else {
            return try await write(to: url, as: format) { CGImageDestinationAddImage($0, image, properties as CFDictionary) }
        }
        let quality = properties[kCGImageDestinationLossyCompressionQuality] as? Double ?? ImageConverter.quality
        let data = try WebP.encode(image, quality: quality)
        do { try data.write(to: url) } catch { throw CodedError(.conversionFailed) }
    }

    static func write(to url: URL, as format: FileFormat, _ add: @escaping (CGImageDestination) -> Void) async throws {
        guard format == .avif else { return try writeNow(to: url, as: format, add) }
        try await OwnThread.run { try writeNow(to: url, as: format, add) }
    }

    static func writeNow(to url: URL, as format: FileFormat, _ add: (CGImageDestination) -> Void) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type(format) as CFString, 1, nil)
        else { throw CodedError(.conversionFailed) }
        add(destination)
        guard CGImageDestinationFinalize(destination) else { throw CodedError(.conversionFailed) }
    }

    init(_ source: CGImageSource, at index: Int, failure: ErrorCode) throws {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { throw CodedError(failure) }
        (self.index, self.width, self.height, self.properties) = (index, width, height, properties)
    }

    var hasAlpha: Bool { properties[kCGImagePropertyHasAlpha] as? Bool == true }
    var depth: Int { properties[kCGImagePropertyDepth] as? Int ?? 8 }
    var orientation: CGImagePropertyOrientation {
        (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
    }

    /// CMYK and Lab images are rendered first, because not every output format can hold them.
    var isSimpleColour: Bool {
        let model = properties[kCGImagePropertyColorModel] as? String as CFString?
        return model == kCGImagePropertyColorModelRGB || model == kCGImagePropertyColorModelGray || model == nil
    }

    var hasDetails: Bool {
        [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary].contains { properties[$0] != nil }
            || (properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] != nil
            || (properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] != nil
    }

    var dotsPerInch: Double {
        let value = properties[kCGImagePropertyDPIWidth] as? Double ?? 72
        return (36...2_400).contains(value) ? value : 72
    }

    var uprightSize: CGSize {
        orientation.rawValue >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    var uprightTransform: CGAffineTransform { transform(orientation) }

    private func transform(_ orientation: CGImagePropertyOrientation) -> CGAffineTransform {
        CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            .orientationTransform(for: orientation)
    }

    func render(
        _ source: CGImageSource, orientation: CGImagePropertyOrientation, isOpaque: Bool, isDeep: Bool
    ) throws -> CGImage {
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { throw CodedError(.inputDamaged) }
        let size = orientation.rawValue >= 5 ? (width: height, height: width) : (width: width, height: height)
        let own = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
        let order: CGBitmapInfo = isDeep ? .byteOrder16Little : []
        guard let space = own ?? CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: size.width, height: size.height, bitsPerComponent: isDeep ? 16 : 8, bytesPerRow: 0,
            space: space, bitmapInfo: alpha.rawValue | order.rawValue) else { throw CodedError(.conversionFailed) }
        if isOpaque {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        context.concatenate(transform(orientation))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw CodedError(.conversionFailed) }
        return result
    }
}
