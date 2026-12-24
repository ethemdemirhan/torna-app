import AVFoundation
import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import ServiceBridge
import Testing
import ToolPlan
@testable import Converters

/// Two seconds. The picture is red in the first second and blue in the second one, with a white square in the
/// upper left quarter. The left channel holds 440 Hz, the right one 1,000 Hz.
private final class Studio {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    private var work: URL { folder.appending(path: "work") }

    init() throws { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    // MARK: Files

    func sound(_ name: String, amplitude: Float = 0.4, seconds: Double = 2) throws -> URL {
        let url = folder.appending(path: name)
        let rate = 44_100.0
        let isAAC = url.pathExtension == "m4a"
        var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: 2]
        settings[AVFormatIDKey] = isAAC ? kAudioFormatMPEG4AAC : kAudioFormatLinearPCM
        if !isAAC {
            settings.merge([AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: url.pathExtension == "aiff"]) { $1 }
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let count = AVAudioFrameCount(rate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        buffer.frameLength = count
        let channels = try #require(buffer.floatChannelData)
        for frame in 0..<Int(count) {
            channels[0][frame] = amplitude * Float(sin(2 * .pi * 440 * Double(frame) / rate))
            channels[1][frame] = amplitude * Float(sin(2 * .pi * 1_000 * Double(frame) / rate))
        }
        try file.write(from: buffer)
        return url
    }

    func movie(
        _ name: String, sound: Bool = true, width: Int = 320, height: Int = 192, metadata: [AVMetadataItem] = [],
        transform: CGAffineTransform = .identity, bitRate: Int = 1_500_000, noise: Bool = false
    ) async throws -> URL {
        let url = folder.appending(path: name)
        let type: AVFileType = url.pathExtension == "mov" ? .mov : .mp4
        let silent = folder.appending(path: "silent-\(name)")
        let writer = try AVAssetWriter(outputURL: silent, fileType: type)
        writer.metadata = metadata
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate]])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var random = UInt32(7)
        // Drawing pixel by pixel is slow in test builds, so equal frames are drawn once.
        var drawn: [Bool: [UInt32]] = [:]
        for frame in 0..<60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
            let pixels = try #require(buffer)
            let isFirstHalf = frame < 30
            if drawn[isFirstHalf] == nil || noise {
                var picture = [UInt32](repeating: isFirstHalf ? 0xFFDC_1414 : 0xFF14_14DC, count: width * height)
                for y in noise ? 0..<height : height / 8..<height * 3 / 8 {
                    for x in noise ? 0..<width : width / 8..<width * 3 / 8 {
                        random = random &* 1_664_525 &+ 1_013_904_223
                        picture[y * width + x] = noise ? random | 0xFF00_0000 : 0xFFFF_FFFF
                    }
                }
                drawn[isFirstHalf] = picture
            }
            let picture = try #require(drawn[isFirstHalf])
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try #require(CVPixelBufferGetBaseAddress(pixels))
            picture.withUnsafeBytes { bytes in
                guard let start = bytes.baseAddress else { return }
                for y in 0..<height { memcpy(base + y * CVPixelBufferGetBytesPerRow(pixels), start + y * width * 4, width * 4) }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        #expect(writer.status == .completed)
        guard sound else {
            try FileManager.default.moveItem(at: silent, to: url)
            return url
        }
        let composition = AVMutableComposition()
        let tone = try self.sound("tone-\(name).m4a")
        for (part, kind) in [(silent, AVMediaType.video), (tone, .audio)] {
            let asset = AVURLAsset(url: part)
            let source = try #require(try await asset.loadTracks(withMediaType: kind).first)
            let track = try #require(composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1)), of: source, at: .zero)
            if kind == .video { track.preferredTransform = transform }
        }
        #expect(try await MediaConverter.export(
            composition, preset: AVAssetExportPresetPassthrough, to: type, at: url, metadata: metadata, progress: { _ in }))
        return url
    }

    static func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.extendedLanguageTag = "und"
        return item
    }

    // MARK: Requests

    /// The same entry point as a request from the app. Results are written as separate files.
    func run(_ plan: ToolPlan, _ urls: URL..., limits: Limits = Limits()) async throws -> (files: [URL], notices: [ConversionNotice]) {
        let formats = try urls.map { try #require(FileFormat(fileExtension: $0.pathExtension)) }
        let output = ToolCatalog.output(for: plan.tool, from: formats[0])
        let request = ServiceRequest(
            action: .tool, declared: formats[0], output: output, others: Array(formats.dropFirst()), plan: plan, trace: .root())
        try plan.validate()
        let before = try urls.map { try Data(contentsOf: $0) }
        let handler = RequestHandler(storage: PrivateStorage(root: work), limits: limits)
        let result: Result<ServiceOutput, any Error>
        do {
            result = .success(try await handler.perform(request, try urls.map { try FileHandle(forReadingFrom: $0) }, EventLog(sinks: [])))
        } catch { result = .failure(error) }
        #expect(try urls.map { try Data(contentsOf: $0) } == before, "originals never change")
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty, "nothing stays behind")
        let made = try result.get()
        try made.handle.seek(toOffset: 0)
        let all = try made.handle.readToEnd() ?? Data()
        var start = 0
        let files = try (made.parts.isEmpty ? [Int64(all.count)] : made.parts).map { part in
            let url = folder.appending(path: "result-\(UUID().uuidString).\(output.rawValue)")
            try all.subdata(in: start..<start + Int(part)).write(to: url)
            start += Int(part)
            return url
        }
        return (files, made.notices)
    }

    func report(_ plan: ToolPlan, _ url: URL) async throws -> ToolReport {
        try ToolReport(reading: Data(contentsOf: try await run(plan, url).files[0]))
    }

    // MARK: Measuring

    func info(_ url: URL) async throws -> MediaInfo { try await MediaInfo(MediaConverter.asset(url), failure: .outputInvalid) }

    /// Red, green and blue of one pixel, from 0 to 255. `x` and `y` are fractions from the upper left corner.
    func color(_ url: URL, at seconds: Double, _ x: Double, _ y: Double) async throws -> [Int] {
        let image: CGImage
        if url.pathExtension == "png" {
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        } else {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 90_000)).image
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(
            x: -x * Double(image.width), y: -(1 - y) * Double(image.height), width: Double(image.width), height: Double(image.height)))
        return pixel.prefix(3).map(Int.init)
    }

    func samples(_ url: URL, channel: Int = 0) async throws -> [Float] {
        let info = try await info(url)
        let track = try #require(info.audioTrack)
        let format = try #require(info.audioFormat)
        let channels = Int(format.mChannelsPerFrame)
        var all: [Float] = []
        try MediaRender.read(info.asset, track, rate: 44_100, channels: channels, seconds: 1, progress: { _ in }) { all += $0 }
        return stride(from: channel, to: all.count, by: channels).map { all[$0] }
    }

    /// Strength of one tone between two times, about half of its amplitude.
    func tone(_ hertz: Double, _ samples: [Float], _ range: ClosedRange<Double>) -> Double {
        let part = samples[Int(range.lowerBound * 44_100)..<min(samples.count, Int(range.upperBound * 44_100))]
        var (real, imaginary) = (0.0, 0.0)
        for (index, sample) in part.enumerated() {
            let angle = 2 * .pi * hertz * Double(index) / 44_100
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
        }
        return (real * real + imaginary * imaginary).squareRoot() / Double(max(part.count, 1))
    }
}

private func isRed(_ color: [Int]) -> Bool { color[0] > 150 && color[1] < 80 && color[2] < 80 }
private func isBlue(_ color: [Int]) -> Bool { color[2] > 150 && color[0] < 80 && color[1] < 80 }
private func isWhite(_ color: [Int]) -> Bool { color.allSatisfy { $0 > 200 } }
private func isBlack(_ color: [Int]) -> Bool { color.allSatisfy { $0 < 25 } }

@Suite(.serialized) struct MediaToolTests {
    @Test(arguments: ["a.mov", "a.mp4"]) func moviesAreTrimmedExactly(_ name: String) async throws {
        let studio = try Studio()
        let result = try await studio.run(.trim(TimeSpan(start: 1.1, end: 1.7)), try await studio.movie(name))
        let info = try await studio.info(result.files[0])
        #expect(abs(info.seconds - 0.6) < 0.08 && info.hasAudio && info.size == CGSize(width: 320, height: 192))
        #expect(isBlue(try await studio.color(result.files[0], at: 0, 0.8, 0.8)), "nothing before the start is left")
        #expect(isWhite(try await studio.color(result.files[0], at: 0.3, 0.25, 0.25)))
        #expect(result.notices == [.videoReencoded])
    }

    @Test(arguments: ["a.wav", "a.m4a", "a.aiff"]) func soundsAreTrimmed(_ name: String) async throws {
        let studio = try Studio()
        let result = try await studio.run(.trim(TimeSpan(start: 0.5, end: 1.25)), try studio.sound(name))
        let samples = try await studio.samples(result.files[0])
        #expect(abs(Double(samples.count) / 44_100 - 0.75) < 0.06)
        #expect(studio.tone(440, samples, 0.1...0.6) > 0.18)
        #expect(result.files[0].pathExtension == URL(filePath: name).pathExtension && result.notices.isEmpty)
    }

    @Test func moviesAreCropped() async throws {
        let studio = try Studio()
        let movie = try await studio.movie("a.mp4")
        // Exactly the white square, which was measured from the upper left corner.
        let square = UnitRect(x: 0.125, y: 0.125, width: 0.25, height: 0.25)
        let result = try await studio.run(.crop(square), movie)
        #expect(try await studio.info(result.files[0]).size == CGSize(width: 80, height: 48))
        for (x, y) in [(0.1, 0.1), (0.9, 0.9), (0.1, 0.9)] { #expect(isWhite(try await studio.color(result.files[0], at: 1.5, x, y))) }
        await #expect(throws: CodedError(.toolPlanInvalid)) {
            _ = try await studio.run(.crop(UnitRect(x: 0, y: 0, width: 0.01, height: 0.01)), movie)
        }
    }

    @Test func turnedMoviesUseUprightCoordinates() async throws {
        let studio = try Studio()
        // As a phone stores portrait movies: lying pixels and a rotation of 90 degrees.
        let turned = try await studio.movie("a.mov", transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 192, ty: 0))
        #expect(try await studio.info(turned).size == CGSize(width: 192, height: 320))
        // The square is in the upper right quarter now.
        #expect(isWhite(try await studio.color(turned, at: 0.5, 0.75, 0.25)))
        let area = UnitRect(x: 0.6, y: 0.1, width: 0.3, height: 0.3)
        let hidden = try await studio.run(.redactMedia(MediaRedaction(
            areas: [TimedRedaction(Redaction(area: area), during: TimeSpan(start: 0, end: 2))])), turned).files[0]
        #expect(try await studio.info(hidden).size == CGSize(width: 192, height: 320))
        #expect(isBlack(try await studio.color(hidden, at: 0.5, 0.75, 0.25)))
        #expect(isRed(try await studio.color(hidden, at: 0.5, 0.25, 0.75)))
        let still = try await studio.run(.snapshot(0.5), turned).files[0]
        #expect(isWhite(try await studio.color(still, at: 0, 0.75, 0.25)))
        let joined = try await studio.run(.join, turned, turned).files[0]
        #expect(isWhite(try await studio.color(joined, at: 2.5, 0.75, 0.25)))
    }

    @Test(arguments: [0.5, 2.0]) func speedKeepsThePitch(_ factor: Double) async throws {
        let studio = try Studio()
        let result = try await studio.run(.speed(factor), try await studio.movie("a.mp4")).files[0]
        let seconds = try await studio.info(result).seconds
        #expect(abs(seconds - 2 / factor) < 0.1)
        #expect(isRed(try await studio.color(result, at: 0.8 / factor, 0.8, 0.8)))
        #expect(isBlue(try await studio.color(result, at: 1.2 / factor, 0.8, 0.8)))
        let samples = try await studio.samples(result)
        let middle = (0.5 / factor)...(1.5 / factor)
        #expect(studio.tone(440, samples, middle) > 5 * studio.tone(440 * factor, samples, middle))
    }

    @Test func differentMoviesAreJoined() async throws {
        let studio = try Studio()
        let result = try await studio.run(
            .join, try await studio.movie("a.mov"), try await studio.movie("b.mp4", sound: false, width: 192, height: 192),
            try await studio.movie("c.mp4"))
        let info = try await studio.info(result.files[0])
        #expect(abs(info.seconds - 6) < 0.15 && info.size == CGSize(width: 320, height: 192))
        #expect(isRed(try await studio.color(result.files[0], at: 0.5, 0.05, 0.8)))
        // The square movie stands in the middle, with black bars.
        #expect(isBlack(try await studio.color(result.files[0], at: 2.5, 0.05, 0.8)))
        #expect(isRed(try await studio.color(result.files[0], at: 2.5, 0.5, 0.8)))
        #expect(isBlue(try await studio.color(result.files[0], at: 5.5, 0.05, 0.8)))
        let samples = try await studio.samples(result.files[0])
        #expect(studio.tone(440, samples, 0.5...1.5) > 0.15 && studio.tone(440, samples, 4.5...5.5) > 0.15)
        #expect(studio.tone(440, samples, 2.5...3.5) < 0.01, "the silent movie stays silent and moves nothing")
    }

    @Test func moviesAreSplit() async throws {
        let studio = try Studio()
        let result = try await studio.run(.splitMedia([0.5, 1.0]), try await studio.movie("a.mov"))
        var lengths: [Double] = []
        for file in result.files { lengths.append(try await studio.info(file).seconds) }
        #expect(lengths.count == 3 && zip(lengths, [0.5, 0.5, 1]).allSatisfy { abs($0 - $1) < 0.08 })
        #expect(isRed(try await studio.color(result.files[1], at: 0.2, 0.8, 0.8)))
        #expect(isBlue(try await studio.color(result.files[2], at: 0.0, 0.8, 0.8)))
    }

    @Test func oneFrameBecomesAPicture() async throws {
        let studio = try Studio()
        let movie = try await studio.movie("a.mp4")
        for (time, check) in [(0.9, isRed), (1.1, isBlue), (2.0, isBlue)] {
            let picture = try await studio.run(.snapshot(time), movie).files[0]
            #expect(picture.pathExtension == "png")
            #expect(check(try await studio.color(picture, at: 0, 0.8, 0.8)))
        }
        await #expect(throws: CodedError(.timeOutOfRange)) { _ = try await studio.run(.snapshot(5), movie) }
    }

    @Test func mutedMoviesHaveNoSoundTrack() async throws {
        let studio = try Studio()
        let result = try await studio.run(.mute, try await studio.movie("a.mov"))
        let info = try await studio.info(result.files[0])
        #expect(!info.hasAudio && info.hasVideo && result.notices.isEmpty, "the picture is not compressed again")
        await #expect(throws: CodedError(.inputNoAudio)) { _ = try await studio.run(.mute, try await studio.movie("b.mov", sound: false)) }
    }

    @Test(arguments: [("a.wav", -16.0), ("a.m4a", -23.0)]) func quietSoundsBecomeAsLoudAsWanted(_ name: String, _ target: Double) async throws {
        let studio = try Studio()
        let result = try await studio.run(.normalize(target), try studio.sound(name, amplitude: 0.02)).files[0]
        var meter = LoudnessMeter(channels: 1, rate: 44_100)
        meter.add(try await studio.samples(result, channel: 0))
        // Both channels add up, so one alone is 3 LUFS lower. The tones are weighted almost alike.
        let loudness = try #require(meter.loudness)
        #expect(abs(loudness + 3 - target) < 1)
    }

    @Test func channelsAreChanged() async throws {
        let studio = try Studio()
        let sound = try studio.sound("a.wav")
        for (change, count, low, high) in [
            (ChannelChange.mono, 1, true, true), (.left, 1, true, false), (.right, 1, false, true), (.swap, 2, false, true),
        ] {
            let result = try await studio.run(.channels(change), sound).files[0]
            #expect(try await studio.info(result).audioFormat?.mChannelsPerFrame == UInt32(count))
            let samples = try await studio.samples(result)
            #expect((studio.tone(440, samples, 0.5...1.5) > 0.05) == low)
            #expect((studio.tone(1_000, samples, 0.5...1.5) > 0.05) == high)
        }
    }

    @Test(arguments: ["a.mov", "a.mp4"]) func hiddenPicturesAndSoundsAreGone(_ name: String) async throws {
        let studio = try Studio()
        let movie = try await studio.movie(name, metadata: [
            Studio.item(.quickTimeMetadataTitle, "Secret title"), Studio.item(.quickTimeMetadataLocationISO6709, "+41.0000+029.0000/")])
        #expect(try await studio.info(movie).hasLocation)
        let square = UnitRect(x: 0.125, y: 0.125, width: 0.25, height: 0.25)
        let result = try await studio.run(.redactMedia(MediaRedaction(
            areas: [TimedRedaction(Redaction(area: square), during: TimeSpan(start: 0.5, end: 1.5))],
            silences: [TimeSpan(start: 0.4, end: 1.4)])), movie)
        let file = result.files[0]
        for time in [0.5, 0.75, 1.0, 1.49] {
            for (x, y) in [(0.14, 0.14), (0.25, 0.25), (0.35, 0.35)] {
                let color = try await studio.color(file, at: time, x, y)
                #expect(isBlack(color), "\(time) \(x) \(color)")
            }
        }
        for time in [0.2, 1.8] { #expect(isWhite(try await studio.color(file, at: time, 0.25, 0.25))) }
        #expect(isRed(try await studio.color(file, at: 0.75, 0.8, 0.8)))
        for channel in 0...1 {
            let samples = try await studio.samples(file, channel: channel)
            // The encoder spreads the neighbouring tone by a few hundredths of a second.
            let hidden = samples[Int(0.45 * 44_100)..<Int(1.35 * 44_100)]
            #expect(hidden.allSatisfy { abs($0) < 0.001 })
            #expect(studio.tone(channel == 0 ? 440 : 1_000, samples, 1.5...1.9) > 0.15)
        }
        let info = try await studio.info(file)
        #expect(!info.hasLocation && info.metadata.isEmpty && !result.notices.contains(.containsLocation))
        #expect(try Data(contentsOf: file).range(of: Data("Secret title".utf8)) == nil)
    }

    @Test(arguments: ["a.wav", "a.m4a"]) func hiddenSoundIsGone(_ name: String) async throws {
        let studio = try Studio()
        let result = try await studio.run(.redactMedia(MediaRedaction(silences: [TimeSpan(start: 0.5, end: 1)])), try studio.sound(name)).files[0]
        let samples = try await studio.samples(result)
        #expect(samples[Int(0.55 * 44_100)..<Int(0.95 * 44_100)].allSatisfy { abs($0) < 0.001 })
        if name == "a.wav" { #expect(samples[22_050..<44_100].allSatisfy { $0 == 0 }, "not one sample is left") }
        #expect(studio.tone(440, samples, 1.1...1.9) > 0.18)
    }

    @Test func soundGetsAPicture() async throws {
        let studio = try Studio()
        let style = SoundPicture(background: PlanColor(red: 0, green: 0, blue: 0.9), wave: .white)
        let result = try await studio.run(.audioToVideo(style), try studio.sound("a.wav")).files[0]
        let info = try await studio.info(result)
        #expect(info.hasVideo && info.hasAudio && abs(info.seconds - 2) < 0.1 && result.pathExtension == "mp4")
        #expect(isBlue(try await studio.color(result, at: 1, 0.5, 0.02)))
        #expect(studio.tone(440, try await studio.samples(result), 0.5...1.5) > 0.15)
    }

    @Test func moviesAreCompressed() async throws {
        let studio = try Studio()
        let movie = try await studio.movie("a.mp4", bitRate: 6_000_000, noise: true)
        let size = try Data(contentsOf: movie).count
        #expect(try Data(contentsOf: try await studio.run(.compress(.quality(0.2)), movie).files[0]).count < size / 2)
        let target = size / 3
        let small = try await studio.run(.compress(.targetBytes(Int64(target))), movie).files[0]
        #expect(try Data(contentsOf: small).count <= target)
        #expect(try await studio.info(small).hasAudio)
        await #expect(throws: CodedError(.compressionNoGain)) { _ = try await studio.run(.compress(.targetBytes(Int64(size * 2))), movie) }
        await #expect(throws: CodedError(.compressionTargetUnreachable)) { _ = try await studio.run(.compress(.targetBytes(5_000)), movie) }
    }

    @Test func soundsAreCompressed() async throws {
        let studio = try Studio()
        let sound = try studio.sound("a.wav", seconds: 5)
        let result = try await studio.run(.compress(.quality(0.5)), sound).files[0]
        #expect(result.pathExtension == "m4a")
        #expect(studio.tone(440, try await studio.samples(result), 0.5...1.5) > 0.15)
        #expect(try Data(contentsOf: try await studio.run(.compress(.targetBytes(40_000)), sound).files[0]).count <= 40_000)
        await #expect(throws: CodedError(.compressionTargetUnreachable)) { _ = try await studio.run(.compress(.targetBytes(1_500)), sound) }
    }

    @Test(arguments: ["a.mov", "a.mp4"]) func descriptionsAreReadChangedAndRemoved(_ name: String) async throws {
        let studio = try Studio()
        let isMOV = name == "a.mov"
        let movie = try await studio.movie(name, metadata: [
            Studio.item(isMOV ? .quickTimeMetadataTitle : .iTunesMetadataSongName, "Old title"),
            Studio.item(isMOV ? .quickTimeMetadataAuthor : .iTunesMetadataArtist, "Somebody"),
            Studio.item(.quickTimeMetadataLocationISO6709, "+41.0000+029.0000/")])
        let before = try await studio.report(.readMetadata, movie)
        #expect(before.hasLocation && before.fields[.title] == "Old title" && before.fields[.author] == "Somebody")

        let changed = try await studio.run(.writeMetadata(MetadataChange(removesLocation: true, values: [.title: "Yeni başlık"])), movie)
        let after = try await studio.report(.readMetadata, changed.files[0])
        #expect(!after.hasLocation && after.fields[.title] == "Yeni başlık" && after.fields[.author] == "Somebody")
        #expect(try Data(contentsOf: changed.files[0]).range(of: Data("Old title".utf8)) == nil)
        #expect(!changed.notices.contains(.containsLocation))

        let clean = try await studio.run(.writeMetadata(MetadataChange(removesAll: true)), movie).files[0]
        #expect(try await studio.report(.readMetadata, clean).entries.isEmpty)
        #expect(try await studio.info(clean).hasAudio)
        if !isMOV {
            await #expect(throws: CodedError(.metadataUnsupported)) {
                _ = try await studio.run(.writeMetadata(MetadataChange(values: [.keywords: "a"])), movie)
            }
        }
    }

    @Test func soundDescriptionsAreChanged() async throws {
        let studio = try Studio()
        let sound = try studio.sound("a.m4a")
        let named = try await studio.run(.writeMetadata(MetadataChange(values: [.title: "Song", .author: "Band"])), sound).files[0]
        #expect(try await studio.report(.readMetadata, named).fields == [.title: "Song", .author: "Band"])
        #expect(studio.tone(440, try await studio.samples(named), 0.5...1.5) > 0.18)
    }

    @Test func descriptionsSurviveEditing() async throws {
        let studio = try Studio()
        let movie = try await studio.movie("a.mov", metadata: [
            Studio.item(.quickTimeMetadataTitle, "Trip"), Studio.item(.quickTimeMetadataLocationISO6709, "+41.0000+029.0000/")])
        let result = try await studio.run(.trim(TimeSpan(start: 0, end: 1)), movie)
        #expect(try await studio.report(.readMetadata, result.files[0]).fields[.title] == "Trip")
        #expect(result.notices.contains(.containsLocation))
    }

    @Test func editorsLearnLengthAndSize() async throws {
        let studio = try Studio()
        let first = try await studio.report(.inspectMedia(.trim), try await studio.movie("a.mov"))
        let movie = try #require(first.media)
        #expect(movie.width == 320 && movie.height == 192 && movie.hasSound && abs(movie.seconds - 2) < 0.1)
        #expect(abs(movie.framesPerSecond - 30) < 1)
        let second = try await studio.report(.inspectMedia(.trim), try studio.sound("a.wav"))
        let sound = try #require(second.media)
        #expect(sound.width == 0 && sound.hasSound && abs(sound.seconds - 2) < 0.01)
    }

    @Test func soundsHaveAWaveformAsPreview() async throws {
        let studio = try Studio()
        let request = ServiceRequest(action: .preview, declared: .wav, output: .wav, trace: .root())
        let output = try await RequestHandler(storage: PrivateStorage(root: studio.folder.appending(path: "work")))
            .perform(request, [try FileHandle(forReadingFrom: try studio.sound("a.wav"))], EventLog(sinks: []))
        let picture = try RawPicture(reading: output.handle, maximumSide: Limits().previewSide)
        #expect(picture.width == 1_000 && picture.pixels.contains { $0 > 0 })
    }

    @Test func refusesWhatDoesNotFit() async throws {
        let studio = try Studio()
        let movie = try await studio.movie("a.mov", sound: false)
        let sound = try studio.sound("a.wav")
        let area = Redaction(area: .full)
        for plan in [ToolPlan.redact([area]), .split(.every(1)), .normalize(-16)] {
            await #expect(throws: CodedError(.conversionUnsupported)) { _ = try await studio.run(plan, movie) }
        }
        await #expect(throws: CodedError(.toolPlanInvalid)) {
            _ = try await studio.run(.redactMedia(MediaRedaction(areas: [TimedRedaction(area, during: TimeSpan(start: 0, end: 1))])), sound)
        }
        await #expect(throws: CodedError(.inputNoAudio)) {
            _ = try await studio.run(.redactMedia(MediaRedaction(silences: [TimeSpan(start: 0, end: 1)])), movie)
        }
        for plan in [ToolPlan.trim(TimeSpan(start: 1, end: 9)), .splitMedia([7]),
                     .redactMedia(MediaRedaction(areas: [TimedRedaction(area, during: TimeSpan(start: 3, end: 4))]))] {
            await #expect(throws: CodedError(.timeOutOfRange)) { _ = try await studio.run(plan, movie) }
        }
        var limits = Limits()
        limits.mediaSeconds = 1
        await #expect(throws: CodedError(.inputTooLong)) { _ = try await studio.run(.trim(TimeSpan(start: 0, end: 1)), movie, limits: limits) }
        limits = Limits()
        limits.videoPixels = 1_000
        await #expect(throws: CodedError(.inputTooManyPixels)) { _ = try await studio.run(.mute, movie, limits: limits) }
        limits = Limits()
        limits.mediaSeconds = 3
        // Each movie is short enough, but the results are not.
        await #expect(throws: CodedError(.inputTooLong)) { _ = try await studio.run(.join, movie, movie, limits: limits) }
        await #expect(throws: CodedError(.inputTooLong)) { _ = try await studio.run(.speed(0.25), movie, limits: limits) }
    }

    @Test func damagedMoviesAreRefused() async throws {
        let studio = try Studio()
        var data = try Data(contentsOf: try await studio.movie("a.mp4"))
        data.replaceSubrange(data.count / 3..<data.count, with: Data(count: data.count - data.count / 3))
        let broken = studio.folder.appending(path: "broken.mp4")
        try data.write(to: broken)
        for plan in [ToolPlan.trim(TimeSpan(start: 0, end: 1)), .mute, .snapshot(1), .inspectMedia(.trim)] {
            await #expect(throws: CodedError.self) { _ = try await studio.run(plan, broken) }
        }
    }

    /// Such a file holds no pictures of its own, only the path of another file on this Mac.
    @Test func moviesThatPointToOtherFilesAreRefused() async throws {
        let studio = try Studio()
        let real = try await studio.movie("real.mov")
        let source = AVURLAsset(url: real)
        let movie = AVMutableMovie()
        movie.defaultMediaDataStorage = nil
        try movie.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1)), of: source, at: .zero, copySampleData: false)
        let pointer = studio.folder.appending(path: "pointer.mov")
        try movie.writeHeader(to: pointer, fileType: .mov)
        #expect(try Data(contentsOf: pointer).count < Data(contentsOf: real).count / 2)
        let refusal = CodedError(.inputExternalReference)
        for plan in [ToolPlan.snapshot(0.5), .trim(TimeSpan(start: 0, end: 1)), .mute, .inspectMedia(.trim), .readMetadata] {
            await #expect(throws: refusal, "\(plan)") { _ = try await studio.run(plan, pointer) }
        }
        await #expect(throws: refusal) { _ = try await studio.run(.join, real, pointer) }
        let handler = RequestHandler(storage: PrivateStorage(root: studio.folder.appending(path: "work")))
        for action in [ServiceAction.convert, .preview] {
            let request = ServiceRequest(action: action, declared: .mov, output: .mp4, trace: .root())
            await #expect(throws: refusal) {
                _ = try await handler.perform(request, [try FileHandle(forReadingFrom: pointer)], EventLog(sinks: []))
            }
        }
    }

    @Test func cancellingStopsQuickly() async throws {
        let studio = try Studio()
        let movie = try await studio.movie("a.mov", width: 1_920, height: 1_088)
        let task = Task { try await studio.run(.speed(0.25), movie) }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        // The service process is ended after two seconds.
        #expect(start.duration(to: .now) < .seconds(1.5))
    }
}

@Suite struct SoundFilterTests {
    @Test func silenceIsExact() {
        let filter = SoundFilter(silences: [TimeSpan(start: 1.0, end: 1.5)])
        // Ten frames per second, two channels, starting at 0.8 seconds.
        let result = filter.apply([Float](repeating: 1, count: 20), channels: 2, start: 0.8, rate: 10)
        #expect(result.prefix(2) == [1, 1] && result.suffix(6).allSatisfy { $0 == 1 } && result.filter { $0 == 0 }.count >= 10)
        #expect(filter.apply([1, 1], channels: 1, start: 9, rate: 10) == [1, 1])
    }

    @Test func channelsAndGain() {
        let samples: [Float] = [0.5, -0.5, 1, 0]
        #expect(SoundFilter(change: .mono).apply(samples, channels: 2, start: 0, rate: 1) == [0, 0.5])
        #expect(SoundFilter(change: .right).apply(samples, channels: 2, start: 0, rate: 1) == [-0.5, 0])
        #expect(SoundFilter(change: .swap).apply(samples, channels: 2, start: 0, rate: 1) == [-0.5, 0.5, 0, 1])
        #expect(SoundFilter(gain: 2).apply(samples, channels: 2, start: 0, rate: 1) == [1, -1, 1, 0])
        #expect(SoundFilter(change: .left).apply([0.25], channels: 1, start: 0, rate: 1) == [0.25], "one channel stays as it is")
    }

    /// The reference value of the standard: a full-scale 997 Hz tone in one channel measures -3.01 LUFS.
    @Test(arguments: [44_100.0, 48_000]) func loudnessMatchesTheStandard(_ rate: Double) throws {
        var meter = LoudnessMeter(channels: 1, rate: rate)
        meter.add((0..<Int(rate * 5)).map { Float(sin(2 * .pi * 997 * Double($0) / rate)) })
        let loudness = try #require(meter.loudness)
        #expect(abs(loudness + 3.01) < 0.05)
        // Already louder than wanted, but the highest sample may not be cut off either.
        #expect(meter.gain(to: 0) < 0.9)
    }

    @Test func pausesDoNotCountAndSilenceStaysSilent() throws {
        let tone = (0..<96_000).map { Float(0.1 * sin(2 * .pi * 997 * Double($0) / 48_000)) }
        var (alone, paused, silent) = (
            LoudnessMeter(channels: 1, rate: 48_000), LoudnessMeter(channels: 1, rate: 48_000), LoudnessMeter(channels: 1, rate: 48_000))
        alone.add(tone)
        paused.add(tone + [Float](repeating: 0, count: 480_000))
        silent.add([Float](repeating: 0, count: 96_000))
        let (first, second) = (try #require(alone.loudness), try #require(paused.loudness))
        #expect(abs(first - second) < 1)
        #expect(silent.loudness == nil && silent.gain(to: -16) == 1)
    }
}
