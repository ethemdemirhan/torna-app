import FileSecurity
import Foundation
import ImageIO
import Observability
import ServiceBridge
import Testing
@testable import Converters

@Suite struct PreviewTests {
    private func preview(_ fixture: Fixture, _ format: FileFormat, limits: Limits = Limits()) async throws -> RawPicture {
        let handler = RequestHandler(storage: PrivateStorage(root: fixture.folder.appending(path: "work")), limits: limits)
        let request = ServiceRequest(action: .preview, declared: format, output: format, trace: .root())
        let source = try FileHandle(forReadingFrom: fixture.input)
        let output = try await handler.preview(request, source, EventLog(sinks: []))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.appending(path: "work").path).isEmpty)
        return try RawPicture(reading: output.handle, maximumSide: limits.previewSide)
    }

    @Test func imagesAreSmallAndUpright() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(width: 2_000, height: 1_000, alpha: false, properties: [kCGImagePropertyOrientation: 6])
        let picture = try await preview(fixture, .png)
        #expect(picture.width == 512 && picture.height == 1_024)
    }

    @Test func colourAndTransparencySurvive() async throws {
        let fixture = try Fixture()
        try fixture.makePNG(alpha: true)
        let picture = try await preview(fixture, .png)
        #expect(picture.width == 40 && picture.height == 20)
        #expect(picture.pixels[0] > 240 && picture.pixels[3] == 255)
        #expect(picture.pixels[39 * 4 + 3] == 0)
    }

    @Test(arguments: [FileFormat.txt, .md]) func textIsDrawnAsAPage(_ format: FileFormat) async throws {
        let fixture = try Fixture()
        try Data("# Title\n\nSome text".utf8).write(to: fixture.input)
        let picture = try await preview(fixture, format)
        #expect(picture.height > picture.width)
        #expect(picture.pixels.contains { $0 < 100 }, "the text must be visible")
    }

    @Test func refusesWrongContentArchivesAndLargeFiles() async throws {
        let fixture = try Fixture()
        try Data("plain text".utf8).write(to: fixture.input)
        await #expect(throws: CodedError(.inputTypeMismatch)) { try await preview(fixture, .png) }
        await #expect(throws: CodedError(.previewUnavailable)) {
            let request = ServiceRequest(action: .preview, declared: .zip, output: .zip, trace: .root())
            _ = try await RequestHandler(storage: PrivateStorage(root: fixture.folder.appending(path: "w")))
                .preview(request, try FileHandle(forReadingFrom: fixture.input), EventLog(sinks: []))
        }
        try fixture.makePNG(width: 200, height: 200, alpha: false)
        var limits = Limits()
        limits.imagePixels = 100
        await #expect(throws: CodedError(.inputTooManyPixels)) { try await preview(fixture, .png, limits: limits) }
    }
}
