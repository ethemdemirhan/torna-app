import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import ServiceBridge
import Testing
@testable import Converters

final class Fixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    var input: URL { folder.appending(path: "input") }
    var output: URL { folder.appending(path: "output-1.jpg") }

    func job(_ output: FileFormat = .jpg, from input: FileFormat = .png, limits: Limits = Limits()) -> ConversionJob {
        ConversionJob(input: self.input, inputFormat: input, output: output, folder: folder, limits: limits)
    }

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    /// Left half is `color`, right half stays transparent (or black without alpha).
    func makePNG(width: Int = 40, height: Int = 20, alpha: Bool, properties: [CFString: Any] = [:]) throws {
        let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: info.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }

    /// Cannot be packed well, so sizes in tests are predictable.
    func noise(width: Int, height: Int) throws -> CGImage {
        var state: UInt32 = 7
        let bytes = (0..<(width * height * 4)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
    }

    func result() throws -> (image: CGImage, properties: [CFString: Any], type: String?) {
        let source = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
        return (try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)),
                try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]),
                CGImageSourceGetType(source) as String?)
    }

    /// RGB of one pixel in sRGB.
    func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: 4)
        return [bytes[0], bytes[1], bytes[2]]
    }
}

@Suite struct ImageConverterTests {
    private let converter = ImageConverter()

    @Test func convertsAndKeepsSizeColourAndProfile() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: false)
        let conversion = try await converter.convert(fixture.job())
        let notices = conversion.notices
        try await converter.verify(conversion, for: fixture.job())
        let result = try fixture.result()
        #expect(notices.isEmpty)
        #expect(result.type == "public.jpeg")
        #expect(result.image.width == 40 && result.image.height == 20)
        #expect((result.properties[kCGImagePropertyProfileName] as? String)?.contains("P3") == true)
        let source = try #require(CGImageSourceCreateWithURL(fixture.input as CFURL, nil))
        let original = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        for x in [5, 35] {
            let (old, new) = (try fixture.pixel(original, x: x, y: 10), try fixture.pixel(result.image, x: x, y: 10))
            #expect(zip(old, new).allSatisfy { abs(Int($0) - Int($1)) <= 6 }, "\(old) became \(new)")
        }
    }

    @Test func transparentAreasBecomeWhite() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: true)
        let conversion = try await converter.convert(fixture.job())
        let notices = conversion.notices
        #expect(notices == [.transparencyFilled])
        let image = try fixture.result().image
        #expect(try fixture.pixel(image, x: 35, y: 10).allSatisfy { $0 > 245 })
        #expect(try fixture.pixel(image, x: 5, y: 10)[0] > 240)
    }

    @Test(arguments: [true, false]) func metadataIsKeptAndLocationIsReported(alpha: Bool) async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: alpha, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 41.0, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 29.0, kCGImagePropertyGPSLongitudeRef: "E"] as [CFString: Any]])
        let conversion = try await converter.convert(fixture.job())
        let notices = conversion.notices
        let properties = try fixture.result().properties
        #expect(notices.contains(.containsLocation))
        #expect(properties[kCGImagePropertyGPSDictionary] != nil)
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
    }

    @Test func tooManyPixelsAreRefusedBeforeDecoding() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: false)
        var limits = Limits()
        limits.imagePixels = 799
        await #expect(throws: CodedError(.inputTooManyPixels)) {
            try await converter.convert(fixture.job(limits: limits))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    /// A tiny file whose header claims 60000 x 60000 pixels.
    @Test func decompressionBombIsRefused() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: false)
        var data = try Data(contentsOf: fixture.input)
        let side = Data([0x00, 0x00, 0xEA, 0x60])
        data.replaceSubrange(16..<20, with: side)
        data.replaceSubrange(20..<24, with: side)
        var checksum = UInt32.max
        for byte in data[12..<29] {
            checksum ^= UInt32(byte)
            for _ in 0..<8 {
                let isOdd = checksum & 1 == 1
                checksum >>= 1
                if isOdd { checksum ^= 0xEDB8_8320 }
            }
        }
        checksum = ~checksum
        data.replaceSubrange(29..<33, with: withUnsafeBytes(of: checksum.bigEndian) { Data($0) })
        try data.write(to: fixture.input)
        await #expect(throws: CodedError(.inputTooManyPixels)) {
            try await converter.convert(fixture.job(limits: Limits()))
        }
    }

    @Test func damagedFilesAreRefused() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(width: 400, height: 400, alpha: true)
        let whole = try Data(contentsOf: fixture.input)
        var flipped = whole
        flipped[whole.count / 2] ^= 0xFF
        for data in [flipped, whole.dropLast(12), whole.prefix(whole.count / 2), whole.prefix(20), Data("nothing".utf8)] {
            try Data(data).write(to: fixture.input)
            await #expect(throws: CodedError(.inputDamaged)) {
                try await converter.convert(fixture.job(limits: Limits()))
            }
        }
    }

    @Test func verificationCatchesAWrongOutput() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: false)
        try FileManager.default.copyItem(at: fixture.input, to: fixture.output)
        await #expect(throws: CodedError(.outputInvalid)) {
            try await converter.verify(Conversion(outputs: [fixture.output]), for: fixture.job())
        }
    }
}

@Suite struct RequestHandlerTests {
    @Test func onlyCataloguedPairsAreAccepted() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: false)
        let source = try FileHandle(forReadingFrom: fixture.input)
        let handler = RequestHandler(storage: PrivateStorage(root: fixture.folder.appending(path: "work")))
        for (input, output) in [(FileFormat.png, FileFormat.txt), (.pdf, .mov), (.png, .png)] {
            let request = ServiceRequest(action: .convert, declared: input, output: output, trace: .root())
            await #expect(throws: CodedError(.conversionUnsupported)) {
                try await handler.handle(request, source, EventLog(sinks: []))
            }
        }
    }

    @Test func everyCataloguedPairHasAConverter() {
        for input in FileFormat.allCases {
            for output in FormatCatalog.outputs(for: input) {
                #expect(RequestHandler.converters.count { $0.supports(input, to: output) } == 1, "\(input) to \(output)")
            }
        }
    }
}

@Suite struct ConversionQualityTests {
    @Test(arguments: [FileFormat.jpg, .heic, .webp, .avif]) func lowerQualityMakesSmallerPictures(_ output: FileFormat) async throws {
        var sizes: [Int] = []
        for quality in [0.2, 1.0] {
            let fixture = try Fixture()
            try await fixture.make(.png, images: [try fixture.noise(width: 200, height: 160)])
            let job = ConversionJob(input: fixture.input, inputFormat: .png, output: output, folder: fixture.folder, quality: quality)
            let conversion = try await ImageConverter().convert(job)
            try await ImageConverter().verify(conversion, for: job)
            sizes.append(try Data(contentsOf: conversion.outputs[0]).count)
        }
        #expect(sizes[0] * 2 < sizes[1], "\(sizes)")
    }
}
