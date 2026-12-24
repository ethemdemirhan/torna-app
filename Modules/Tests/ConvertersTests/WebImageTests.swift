import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import Testing
@testable import Converters

@Suite struct WebImageTests {
    private let space = "xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink'"

    private func svg(_ fixture: Fixture, _ body: String, size: String = "width='40' height='20'", head: String = "") throws {
        try Data("\(head)<svg \(space) \(size)>\(body)</svg>".utf8).write(to: fixture.input)
    }

    private func convert(_ fixture: Fixture, to output: FileFormat = .png, from input: FileFormat = .svg) async throws -> Conversion {
        let converter: any Converter = input == .svg ? SVGConverter() : ImageConverter()
        let job = fixture.job(output, from: input)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        return conversion
    }

    @Test func opacitySurvivesInWebP() async throws {
        let fixture = try Fixture()
        try svg(fixture, "<rect width='40' height='20' fill='#e01010' fill-opacity='0.5'/>")
        let image = try fixture.open(try await convert(fixture, to: .webp).outputs[0])
        #expect(image.width == 2_048 && image.height == 1_024)
        // The pixel is multiplied by its opacity again when it is drawn.
        let pixel = try fixture.pixel(image, x: 1_000, y: 500)
        #expect(abs(Int(pixel[0]) - 112) < 8 && pixel[1] < 20, "\(pixel)")
    }

    /// The encoder of the system stops for ever when it blocks every shared thread.
    @Test(.timeLimit(.minutes(1))) func manyAVIFFilesAtOnce() async throws {
        let picture = try Fixture().picture()
        let sizes = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    let fixture = try Fixture()
                    let url = fixture.folder.appending(path: "a.avif")
                    try await Image.save(picture, [:], to: url, as: .avif)
                    return try Data(contentsOf: url).count
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(sizes.count == 40 && sizes.allSatisfy { $0 > 100 })
    }

    @Test func tooLargePicturesAreNotWrittenAsWebP() async throws {
        let fixture = try Fixture()
        try await fixture.make(.png, images: [try fixture.picture(width: 16_400, height: 2)])
        await #expect(throws: CodedError(.outputTooLarge)) { try await convert(fixture, to: .webp, from: .png) }
    }

    @Test func firstPictureOfAnAnimationIsUsed() async throws {
        let fixture = try Fixture()
        try await fixture.make(.gif, images: [try fixture.picture(), try fixture.picture()])
        let conversion = try await convert(fixture, from: .gif)
        #expect(conversion.notices == [.onlyFirstImage])
        let whole = try Data(contentsOf: fixture.input)
        try whole.dropLast(10).write(to: fixture.input)
        await #expect(throws: CodedError(.inputDamaged)) { try await convert(fixture, from: .gif) }
    }

    @Test(arguments: FormatCatalog.outputs(for: .svg)) func drawingsKeepTheirShape(_ output: FileFormat) async throws {
        let fixture = try Fixture()
        try svg(fixture, "<rect width='20' height='20' fill='#e01010'/><rect x='20' width='20' height='20' fill='#1010e0'/>",
                head: "<?xml version='1.0' encoding='UTF-8'?><!DOCTYPE svg PUBLIC '-//W3C//DTD SVG 1.1//EN' 'http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd'>")
        let conversion = try await convert(fixture, to: output)
        #expect(conversion.notices.isEmpty)
        let image = if output == .pdf {
            try PDFSource.render(try #require(PDFSource.open(conversion.outputs[0], limits: Limits(), readsText: false).page(at: 0)), dotsPerInch: 72, maximumPixels: 1e6)
        } else { try fixture.open(conversion.outputs[0]) }
        #expect(image.width == 2 * image.height)
        let colours = [try fixture.colour(image, 0.25, 0.5), try fixture.colour(image, 0.75, 0.5)]
        #expect(colours == ["red", "blue"])
    }

    @Test func emptyPartsBecomeWhiteInJPG() async throws {
        let fixture = try Fixture()
        try svg(fixture, "<rect width='20' height='20' fill='red'/>")
        #expect(try await convert(fixture, to: .jpg).notices == [.transparencyFilled])
    }

    /// The reader of the system would show this file. T14 for pictures.
    @Test func drawingsNeverShowOtherFiles() async throws {
        let fixture = try Fixture()
        try await fixture.make(.png, images: [try fixture.picture()])
        let other = fixture.folder.appending(path: "other.png")
        try FileManager.default.copyItem(at: fixture.input, to: other)
        let inline = "data:image/png;base64," + (try Data(contentsOf: other)).base64EncodedString()
        for (body, notices, shows) in [
            ("<image width='40' height='20' xlink:href='\(other.absoluteString)'/>", [ConversionNotice.imagesDropped(1)], false),
            ("<image width='40' height='20' href='other.png'/>", [.imagesDropped(1)], false),
            ("<style>@import url('other.css');</style><script>x()</script>", [.contentDropped], false),
            ("<rect width='40' height='20' style=\"fill:url('\(other.absoluteString)#a')\" fill='none'/>", [.contentDropped], false),
            ("<image width='40' height='20' xlink:href='\(inline)'/>", [], true),
        ] {
            try svg(fixture, body)
            let conversion = try await convert(fixture)
            #expect(conversion.notices == notices, "\(body.prefix(60))")
            let image = try fixture.open(conversion.outputs[0])
            let pixel = try fixture.pixel(image, x: image.width / 4, y: image.height / 2)
            #expect((pixel.contains { $0 > 0 }) == shows, "\(body.prefix(60)) \(pixel)")
        }
    }

    /// A style sheet can connect patterns just like an attribute does.
    @Test func styleSheetsCountToo() async throws {
        let fixture = try Fixture()
        var (patterns, rules) = ("", "")
        for level in 0...7 {
            let content = level == 0 ? "<rect width='1' height='1'/>" : String(repeating: "<rect class='c\(level)' width='9' height='9'/>", count: 10)
            patterns += "<pattern id='p\(level)' width='1' height='1'>\(content)</pattern>"
            if level > 0 { rules += ".c\(level) { fill: url(#p\(level - 1)) }" }
        }
        for style in [rules, rules.replacing(".c", with: "rect.c"), "* { fill: url(#p1) }"] {
            try svg(fixture, "<style>\(style)</style><defs>\(patterns)</defs><rect width='9' height='9' style='fill:url(#p7)'/>")
            await #expect(throws: CodedError(.inputArchiveUnsafe), "\(style.prefix(20))") { try await convert(fixture) }
        }
        // What drawing programs write.
        try svg(fixture, """
            <defs><style>.a{fill:url(#g);}.a,.b{clip-path:url(#c);} /* note */ #d > rect{fill:url(#g)}</style><clipPath id='c'><rect width='20' height='20'/></clipPath>
            <linearGradient id='g'><stop offset='0' stop-color='#e01010'/></linearGradient></defs><g class='b x' id='d'><rect class='a' width='40' height='20'/></g>
            """)
        #expect(try await convert(fixture).notices.isEmpty)
    }

    @Test func drawingsThatNeverEndAreRefused() async throws {
        let fixture = try Fixture()
        var groups = "<g id='u0'><rect width='1' height='1'/></g>"
        for level in 1...7 { groups += "<g id='u\(level)'>\(String(repeating: "<use xlink:href='#u\(level - 1)'/>", count: 10))</g>" }
        let started = ContinuousClock.now
        for (body, head) in [
            ("<defs>\(groups)</defs><use href='#u7'/>", ""), ("<g id='a'><use href='#a'/></g>", ""),
            ("<text>&a;</text>", "<!DOCTYPE svg [<!ENTITY a SYSTEM 'file:///etc/hosts'>]>"),
            (String(repeating: "<g>", count: 300) + String(repeating: "</g>", count: 300), ""),
        ] {
            try svg(fixture, body, head: head)
            await #expect(throws: CodedError(.inputArchiveUnsafe), "\(body.prefix(40))") { try await convert(fixture) }
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        try Data("<html></html>".utf8).write(to: fixture.input)
        await #expect(throws: CodedError(.inputTypeMismatch)) { try await convert(fixture) }
        try Data("<svg".utf8).write(to: fixture.input)
        await #expect(throws: CodedError(.inputDamaged)) { try await convert(fixture) }
    }
}
