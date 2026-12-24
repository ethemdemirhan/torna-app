import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import PDFKit
import Testing
import ToolPlan
@testable import Converters

private let red: [UInt8] = [255, 0, 0], green: [UInt8] = [0, 255, 0], blue: [UInt8] = [0, 0, 255], white: [UInt8] = [255, 255, 255]

/// Top left red, top right green, bottom left blue, bottom right white.
private final class ToolFixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    static func quarters(width: Int, height: Int, noise: Bool = false) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for (index, color) in [blue, white, red, green].enumerated() {
            context.setFillColor(CGColor(srgbRed: Double(color[0]) / 255, green: Double(color[1]) / 255, blue: Double(color[2]) / 255, alpha: 1))
            context.fill(CGRect(x: index % 2 * width / 2, y: index / 2 * height / 2, width: width / 2, height: height / 2))
        }
        if noise {
            var state: UInt32 = 7
            let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
            for index in 0..<(width * height * 4) {
                state = state &* 1_664_525 &+ 1_013_904_223
                bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        return try #require(context.makeImage())
    }

    func input(
        _ name: String = "input", _ format: FileFormat = .png, width: Int = 80, height: Int = 40, noise: Bool = false,
        properties: [CFString: Any] = [:]
    ) async throws -> ToolJob.Input {
        let url = folder.appending(path: "\(name).\(format.rawValue)")
        let picture = try Self.quarters(width: width, height: height, noise: noise)
        if format == .webp { try await Image.save(picture, properties, to: url, as: format) } else {
            try await Image.write(to: url, as: format) { CGImageDestinationAddImage($0, picture, properties as CFDictionary) }
        }
        return ToolJob.Input(url: url, format: format)
    }

    @discardableResult
    func run(_ plan: ToolPlan, _ inputs: [ToolJob.Input], to output: FileFormat = .png) async throws -> (notices: [ConversionNotice], url: URL) {
        let job = ToolJob(plan: plan, inputs: inputs, output: output, folder: folder, limits: Limits())
        try plan.validate()
        let before = try inputs.map { try Data(contentsOf: $0.url) }
        let conversion = try await ImageTools.apply(job)
        try ImageTools.verify(conversion, for: job)
        #expect(try inputs.map { try Data(contentsOf: $0.url) } == before)
        return (conversion.notices, try #require(conversion.outputs.first))
    }
}

private struct Result {
    let image: CGImage
    let properties: [CFString: Any]
    let source: CGImageSource
    private let bytes: [UInt8]

    init(_ url: URL) throws {
        source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        bytes = Array(UnsafeRawBufferPointer(start: try #require(context.data), count: image.width * image.height * 4))
    }

    var size: [Int] { [image.width, image.height] }
    /// Measured from the top left corner.
    subscript(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[(y * image.width + x) * 4..<(y * image.width + x) * 4 + 3]) }
    func isNear(_ x: Int, _ y: Int, _ color: [UInt8], within distance: Int = 12) -> Bool {
        zip(self[x, y], color).allSatisfy { abs(Int($0) - Int($1)) <= distance }
    }
}

@Suite struct ImageToolTests {
    private let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 41.0, kCGImagePropertyGPSLatitudeRef: "N",
                                        kCGImagePropertyGPSLongitude: 29.0, kCGImagePropertyGPSLongitudeRef: "E"]

    @Test func turnsAndFlipsLikeTheEditorSays() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input()
        var edit = ImageEdit()
        edit.quarterTurns = 1
        var result = try Result(try await fixture.run(.edit(edit), [input]).url)
        #expect(result.size == [40, 80])
        #expect(result.isNear(5, 5, blue) && result.isNear(35, 5, red) && result.isNear(5, 75, white) && result.isNear(35, 75, green))
        edit.quarterTurns = 0
        edit.flipsHorizontally = true
        result = try Result(try await fixture.run(.edit(edit), [input]).url)
        #expect(result.isNear(5, 5, green) && result.isNear(75, 5, red) && result.isNear(5, 35, white))
        edit = ImageEdit()
        edit.flipsVertically = true
        edit.longerSide = 40
        result = try Result(try await fixture.run(.edit(edit), [input]).url)
        #expect(result.size == [40, 20] && result.isNear(3, 3, blue) && result.isNear(36, 16, green))
    }

    @Test func changesLightAndColour() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input()
        var edit = ImageEdit()
        edit.saturation = -1
        var pixel = try Result(try await fixture.run(.edit(edit), [input]).url)[5, 5]
        #expect(Int(pixel.max() ?? 0) - Int(pixel.min() ?? 0) <= 3)
        edit = ImageEdit()
        edit.exposure = -1
        pixel = try Result(try await fixture.run(.edit(edit), [input]).url)[75, 35]
        #expect(pixel.allSatisfy { $0 < 200 })
        edit = ImageEdit()
        edit.warmth = 1
        pixel = try Result(try await fixture.run(.edit(edit), [input]).url)[75, 35]
        #expect(pixel[0] > pixel[2], "warmer white has more red than blue: \(pixel)")
    }

    @Test func rotatedPhotosAreCutInTheirUprightView() async throws {
        let fixture = try ToolFixture()
        // Stored lying on its side: shown, it is 40 wide and 80 high.
        let input = try await fixture.input(properties: [kCGImagePropertyOrientation: 6])
        let result = try Result(try await fixture.run(.crop(UnitRect(x: 0, y: 0, width: 0.5, height: 0.25)), [input]).url)
        #expect(result.size == [20, 20])
        #expect(result.isNear(10, 10, blue))
        #expect((result.properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    @Test func cropKeepsExactPixelsAndDetails() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input("photo", .jpg, properties: [kCGImagePropertyGPSDictionary: gps])
        let output = try await fixture.run(.crop(UnitRect(x: 0.5, y: 0, width: 0.5, height: 0.5)), [input], to: .jpg)
        let result = try Result(output.url)
        #expect(result.size == [40, 20] && result.isNear(20, 10, green))
        #expect(output.notices == [.containsLocation] && result.properties[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func frameSurroundsThePicture() async throws {
        let fixture = try ToolFixture()
        let style = FrameStyle(width: 0.25, cornerRadius: 0, color: .black)
        let result = try Result(try await fixture.run(.frame(style), [try await fixture.input()]).url)
        #expect(result.size == [100, 60] && result[2, 2] == [0, 0, 0] && result.isNear(15, 15, red) && result.isNear(85, 45, white))
    }

    @Test func annotationsAreDrawnWhereTheyWerePlaced() async throws {
        let fixture = try ToolFixture()
        func mark(_ shape: Annotation.Shape) -> Annotation { Annotation(shape: shape, color: .black, lineWidth: 0.02) }
        let result = try Result(try await fixture.run(.annotate([
            mark(.rectangle(UnitRect(x: 0.5, y: 0, width: 0.5, height: 0.5))),
            mark(.line([UnitPoint2D(x: 0, y: 0.25), UnitPoint2D(x: 0.4, y: 0.25)])),
            mark(.arrow(from: UnitPoint2D(x: 0.1, y: 0.75), to: UnitPoint2D(x: 0.4, y: 0.75))),
            mark(.text("███", at: UnitPoint2D(x: 0.6, y: 0.55), size: 0.3)),
        ]), [try await fixture.input(width: 800, height: 400)]).url)
        #expect(result.isNear(402, 100, [0, 0, 0]) && result.isNear(600, 100, green))
        #expect(result.isNear(100, 100, [0, 0, 0]) && result.isNear(100, 50, red))
        #expect(result.isNear(200, 300, [0, 0, 0]) && result.isNear(200, 350, blue))
        #expect(result.isNear(520, 290, [0, 0, 0]), "text starts at its top left corner")
        #expect(result.isNear(500, 380, white))
    }

    // MARK: Redact

    @Test(arguments: [FileFormat.png, .jpg, .heic, .tiff, .bmp, .avif, .webp])
    func redactedPixelsAreGone(_ format: FileFormat) async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input("secret", format, width: 160, height: 80)
        let area = UnitRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let result = try Result(try await fixture.run(.redact([Redaction(area: area)]), [input], to: format).url)
        #expect(result.size == [160, 80])
        for y in stride(from: 0, to: 39, by: 3) {
            for x in stride(from: 0, to: 79, by: 3) { #expect(result.isNear(x, y, [0, 0, 0], within: 6)) }
        }
        #expect(result.isNear(120, 20, green) && result.isNear(40, 60, blue))
    }

    /// Counts JPEG starts in the raw bytes. ImageIO cannot tell, because it returns the picture itself
    /// when there is no small preview.
    private func pictureCount(_ url: URL) throws -> Int {
        let bytes = [UInt8](try Data(contentsOf: url))
        return (0..<(bytes.count - 2)).count { bytes[$0] == 0xFF && bytes[$0 + 1] == 0xD8 && bytes[$0 + 2] == 0xFF }
    }

    @Test func redactionRemovesDetailsAndSmallPreviews() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input("secret", .jpg, width: 800, height: 400, properties: [
            kCGImageDestinationEmbedThumbnail: true, kCGImagePropertyGPSDictionary: gps,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "MARKER-COMMENT"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "MARKER-ARTIST"]])
        #expect(try pictureCount(input.url) == 2, "the source must contain a small preview for this test to mean anything")
        #expect(try Data(contentsOf: input.url).range(of: Data("MARKER-ARTIST".utf8)) != nil)
        let output = try await fixture.run(.redact([Redaction(area: UnitRect(x: 0, y: 0, width: 0.5, height: 1))]), [input], to: .jpg)
        let result = try Result(output.url)
        #expect(try pictureCount(output.url) == 1)
        #expect(result.properties[kCGImagePropertyGPSDictionary] == nil && output.notices.isEmpty)
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(result.source, 0, kCGImageAuxiliaryDataTypeDepth) == nil)
        #expect(try Data(contentsOf: output.url).range(of: Data("MARKER".utf8)) == nil)
    }

    @Test func aRedactionNeverLeavesAVisibleEdge() async throws {
        let fixture = try ToolFixture()
        // Borders fall inside pixels 10 and 30.
        let area = UnitRect(x: 10.4 / 80, y: 10.4 / 40, width: 20.2 / 80, height: 5.2 / 40)
        let result = try Result(try await fixture.run(.redact([Redaction(area: area)]), [try await fixture.input()]).url)
        for x in 10...30 { for y in 10...15 { #expect(result[x, y] == [0, 0, 0]) } }
        #expect(result.isNear(9, 12, red) && result.isNear(31, 12, red))
    }

    @Test func solidWinsWhereAreasOverlap() async throws {
        let fixture = try ToolFixture()
        let result = try Result(try await fixture.run(.redact([
            Redaction(area: UnitRect(x: 0, y: 0, width: 0.5, height: 0.5)), Redaction(area: .full, style: .pixelate),
        ]), [try await fixture.input()]).url)
        #expect(result[10, 10] == [0, 0, 0] && result[70, 5] != [0, 0, 0])
    }

    @Test(arguments: [Redaction.Style.pixelate, .blur]) func softStylesChangeOnlyTheirArea(_ style: Redaction.Style) async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input(width: 160, height: 80, noise: true)
        let before = try Result(input.url)
        let area = UnitRect(x: 0, y: 0, width: 0.5, height: 1)
        let after = try Result(try await fixture.run(.redact([Redaction(area: area, style: style)]), [input]).url)
        let changed = (0..<80).count { after[$0, 40] != before[$0, 40] }
        #expect(changed > 70 && (80..<160).allSatisfy { after[$0, 40] == before[$0, 40] })
    }

    // MARK: Compress, collage and PDF

    @Test func compressionReachesItsTarget() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input("big", .jpg, width: 600, height: 400, noise: true)
        let before = try ImageTools.size(input.url)
        for target in [before / 2, before / 20] {
            let url = try await fixture.run(.compress(.targetBytes(target)), [input], to: .jpg).url
            #expect(try ImageTools.size(url) <= target)
            try FileManager.default.removeItem(at: url)
        }
        let lower = try await fixture.run(.compress(.quality(0.3)), [input], to: .jpg).url
        #expect(try ImageTools.size(lower) < before && Result(lower).size == [600, 400])
    }

    @Test func uselessCompressionIsRefused() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input("small", .jpg, properties: [kCGImageDestinationLossyCompressionQuality: 0.05])
        await #expect(throws: CodedError(.compressionNoGain)) { try await fixture.run(.compress(.quality(1)), [input], to: .jpg) }
        // The description alone is larger than the target, however small the picture gets.
        let wordy = try await fixture.input("wordy", .jpg, properties: [
            kCGImagePropertyTIFFDictionary: Dictionary(uniqueKeysWithValues: [
                kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright, kCGImagePropertyTIFFImageDescription, kCGImagePropertyTIFFModel,
            ].map { ($0, String(repeating: "a", count: 400)) })])
        await #expect(throws: CodedError(.compressionTargetUnreachable)) {
            try await fixture.run(.compress(.targetBytes(1_000)), [wordy], to: .jpg)
        }
    }

    @Test func collagePlacesPicturesInReadingOrder() async throws {
        let fixture = try ToolFixture()
        var inputs: [ToolJob.Input] = []
        for index in 1...3 { inputs.append(try await fixture.input("p\(index)", width: 100, height: 100)) }
        let style = CollageStyle(columns: 2, spacing: 0.1, background: .black)
        let result = try Result(try await fixture.run(.collage(style), inputs).url)
        #expect(result.size == [2_760, 2_760] && result[5, 5] == [0, 0, 0])
        #expect(result.isNear(200, 200, red) && result.isNear(1_500, 200, red) && result.isNear(200, 1_500, red))
        #expect(result[2_000, 2_000] == [0, 0, 0], "the fourth cell is empty")
    }

    @Test func picturesBecomePDFPages() async throws {
        let fixture = try ToolFixture()
        let inputs = [try await fixture.input("wide"), try await fixture.input("tall", .jpg, width: 40, height: 80)]
        let document = try #require(PDFDocument(url: try await fixture.run(.imagesToPDF(.a4), inputs, to: .pdf).url))
        #expect(document.pageCount == 2)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 842, height: 595))
        #expect(document.page(at: 1)?.bounds(for: .mediaBox).size == CGSize(width: 595, height: 842))
        let fitted = try #require(PDFDocument(url: try await fixture.run(.imagesToPDF(.fitImage), inputs, to: .pdf).url))
        #expect(fitted.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 80, height: 40))
    }

    @Test func damagedPicturesAreRefused() async throws {
        let fixture = try ToolFixture()
        let input = try await fixture.input()
        try Data(try Data(contentsOf: input.url).prefix(120)).write(to: input.url)
        await #expect(throws: CodedError(.inputDamaged)) { try await fixture.run(.crop(.full), [input]) }
    }
}
