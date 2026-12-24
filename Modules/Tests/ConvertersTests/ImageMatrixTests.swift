import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import Testing
@testable import Converters

private let images: [FileFormat] = [.jpg, .png, .heic, .tiff, .bmp, .webp, .avif]

extension Fixture {
    /// Red on the left, blue on the right.
    func picture(width: Int = 64, height: Int = 32) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        return try #require(context.makeImage())
    }

    func make(_ format: FileFormat, images: [CGImage], properties: [CFString: Any] = [:]) async throws {
        if format == .webp || format == .avif { return try await Image.save(images[0], properties, to: input, as: format) }
        let destination = try #require(CGImageDestinationCreateWithURL(
            input as CFURL, Image.type(format) as CFString, images.count, nil))
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        #expect(CGImageDestinationFinalize(destination))
    }

    func open(_ url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// Position is given as a fraction of the size, from the bottom left.
    func colour(_ image: CGImage, _ x: Double, _ y: Double) throws -> String {
        let value = try pixel(image, x: Int(Double(image.width) * x), y: Int(Double(image.height) * y))
        return value[0] > 180 && value[2] < 80 ? "red" : value[2] > 180 && value[0] < 80 ? "blue" : "\(value)"
    }
}

@Suite struct ImageMatrixTests {
    private let converter = ImageConverter()

    @Test(arguments: images, images + [.pdf]) func everyPairKeepsSizeAndColours(from: FileFormat, to: FileFormat) async throws {
        guard from != to else { return }
        let fixture = try Fixture()
        try await fixture.make(from, images: [try fixture.picture()])
        let job = fixture.job(to, from: from)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        #expect(conversion.notices.isEmpty)
        let image: CGImage
        if to == .pdf {
            let page = try #require(try PDFSource.open(job.outputURL(), limits: Limits(), readsText: false).page(at: 0))
            image = try PDFSource.render(page, dotsPerInch: 72, maximumPixels: 1_000_000)
        } else { image = try fixture.open(job.outputURL()) }
        #expect(image.width == 64 && image.height == 32)
        let colours = [try fixture.colour(image, 0.25, 0.5), try fixture.colour(image, 0.75, 0.5)]
        #expect(colours == ["red", "blue"])
    }

    /// Orientation 6 means that the left side of the stored pixels is the top of the picture.
    @Test(arguments: [FileFormat.png, .bmp, .webp, .avif, .pdf]) func rotationIsAppliedWhereItCannotBeStored(to: FileFormat) async throws {
        let fixture = try Fixture()
        try await fixture.make(.jpg, images: [try fixture.picture()], properties: [kCGImagePropertyOrientation: 6])
        let job = fixture.job(to, from: .jpg)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        let image: CGImage
        if to == .pdf {
            let page = try #require(try PDFSource.open(job.outputURL(), limits: Limits(), readsText: false).page(at: 0))
            image = try PDFSource.render(page, dotsPerInch: 72, maximumPixels: 1_000_000)
        } else {
            image = try fixture.open(job.outputURL())
            let source = try #require(CGImageSourceCreateWithURL(job.outputURL() as CFURL, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            #expect((properties?[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        }
        #expect(image.width == 32 && image.height == 64)
        let colours = [try fixture.colour(image, 0.5, 0.75), try fixture.colour(image, 0.5, 0.25)]
        #expect(colours == ["red", "blue"])
    }

    /// ImageIO opens most of these files without an error and shows grey for the missing part.
    @Test(arguments: images) func cutFilesAreRefused(format: FileFormat) async throws {
        let fixture = try Fixture()
        try await fixture.make(format, images: [try fixture.picture(width: 600, height: 400)])
        let whole = try Data(contentsOf: fixture.input)
        for size in [whole.count / 2, whole.count - 20] {
            try whole.prefix(size).write(to: fixture.input)
            await #expect(throws: CodedError(.inputDamaged), "\(size) of \(whole.count)") {
                try await converter.convert(fixture.job(format == .png ? .jpg : .png, from: format))
            }
        }
    }

    @Test func dataAfterTheEndOfAPhotoIsAccepted() async throws {
        let fixture = try Fixture()
        try await fixture.make(.jpg, images: [try fixture.picture()])
        try (Data(contentsOf: fixture.input) + Data("appended by a phone".utf8)).write(to: fixture.input)
        let job = fixture.job(.png, from: .jpg)
        try await converter.verify(try await converter.convert(job), for: job)
    }

    @Test func tiffPagesBecomePDFPages() async throws {
        let fixture = try Fixture()
        try await fixture.make(.tiff, images: [try fixture.picture(), try fixture.picture(width: 20, height: 20)])
        let conversion = try await converter.convert(fixture.job(.pdf, from: .tiff))
        #expect(conversion.notices.isEmpty)
        #expect(CGPDFDocument(conversion.outputs[0] as CFURL)?.numberOfPages == 2)
        #expect(try await converter.convert(fixture.job(.png, from: .tiff)).notices == [.onlyFirstImage])
    }

    @Test func lostPhotoDetailsAreReported() async throws {
        let fixture = try Fixture()
        try await fixture.make(.jpg, images: [try fixture.picture()], properties: [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:01 10:00:00"] as [CFString: Any]])
        for (output, notices) in [(FileFormat.bmp, [ConversionNotice.metadataDropped]), (.webp, [.metadataDropped]), (.pdf, [.metadataDropped]), (.heic, [])] {
            #expect(try await converter.convert(fixture.job(output, from: .jpg)).notices == notices)
        }
    }
}
