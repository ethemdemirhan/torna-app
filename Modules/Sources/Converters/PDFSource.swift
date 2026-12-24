import AppKit
import FileSecurity
import Foundation
import Observability
import PDFKit

enum PDFSource {
    static func open(_ url: URL, limits: Limits, readsText: Bool, password: String? = nil) throws -> PDFDocument {
        guard let document = PDFDocument(url: url) else { throw CodedError(.inputDamaged) }
        // A PDF that only restricts editing opens without a password.
        if document.isLocked {
            guard let password else { throw CodedError(.pdfPasswordRequired) }
            guard document.unlock(withPassword: password), !document.isLocked else { throw CodedError(.pdfPasswordWrong) }
        }
        guard !readsText || document.allowsCopying else { throw CodedError(.inputProtected) }
        guard document.pageCount > 0 else { throw CodedError(.inputDamaged) }
        guard document.pageCount <= limits.pdfPages else { throw CodedError(.inputTooManyPages) }
        return document
    }

    /// Draws a page on white. The scale shrinks for huge pages.
    static func render(_ page: PDFPage, dotsPerInch: Double, maximumPixels: Double) throws -> CGImage {
        let box = page.bounds(for: .cropBox)
        let isTurned = page.rotation % 180 != 0
        let size = isTurned ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width >= 1, size.height >= 1, size.width.isFinite, size.height.isFinite
        else { throw CodedError(.inputDamaged) }
        let scale = min(dotsPerInch / 72, (maximumPixels / (size.width * size.height)).squareRoot())
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CodedError(.conversionFailed) }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { throw CodedError(.conversionFailed) }
        return image
    }

    /// Pictures placed directly on the page. Pictures inside nested forms are not counted.
    static func imageCount(_ page: PDFPage) -> Int {
        var node = page.pageRef?.dictionary
        // Resources may be inherited from a parent. A damaged file may contain a circle.
        for _ in 0..<20 {
            guard let current = node else { return 0 }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources {
                var objects: CGPDFDictionaryRef?
                guard CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return 0 }
                var count = 0
                CGPDFDictionaryApplyBlock(objects, { _, object, _ in
                    var stream: CGPDFStreamRef?
                    guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                          let dictionary = CGPDFStreamGetDictionary(stream) else { return true }
                    var isMask: CGPDFBoolean = 0
                    CGPDFDictionaryGetBoolean(dictionary, "ImageMask", &isMask)
                    if isMask == 0, name(dictionary, "Subtype") == "Image" { count += 1 }
                    return true
                }, nil)
                return count
            }
            var parent: CGPDFDictionaryRef?
            node = CGPDFDictionaryGetDictionary(current, "Parent", &parent) ? parent : nil
        }
        return 0
    }

    private static func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }
}

/// PDF pages as pictures.
public struct PDFImageConverter: Converter {
    private static let dotsPerInch = 200.0
    private static let maximumPixels = 50_000_000.0
    public var component: LogComponent { .pdf }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        input == .pdf && (output == .png || output == .jpg)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let document = try PDFSource.open(job.input, limits: job.limits, readsText: false, password: job.password)
        var outputs: [URL] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = document.page(at: index) else { throw CodedError(.inputDamaged) }
                let image = try PDFSource.render(
                    page, dotsPerInch: Self.dotsPerInch, maximumPixels: Self.maximumPixels)
                let url = job.outputURL(index + 1)
                try Image.writeNow(to: url, as: job.output) {
                    CGImageDestinationAddImage($0, image, [
                        kCGImageDestinationLossyCompressionQuality: job.quality,
                        kCGImagePropertyDPIWidth: Self.dotsPerInch, kCGImagePropertyDPIHeight: Self.dotsPerInch,
                    ] as CFDictionary)
                }
                outputs.append(url)
            }
            job.progress(Double(index + 1) / Double(document.pageCount))
        }
        return Conversion(outputs: outputs)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        let document = try PDFSource.open(job.input, limits: job.limits, readsText: false, password: job.password)
        guard conversion.outputs.count == document.pageCount else { throw CodedError(.outputInvalid) }
        for output in conversion.outputs {
            let source = try Image.source(output, failure: .outputInvalid)
            guard CGImageSourceGetType(source) as String? == Image.type(job.output),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw CodedError(.outputInvalid) }
        }
    }
}
