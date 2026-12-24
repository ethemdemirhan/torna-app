import AVFoundation
import CoreGraphics
import FileSecurity
import Foundation
import Observability
import Testing
@testable import Converters

private final class MediaFixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    func job(_ from: FileFormat, _ to: FileFormat, limits: Limits = Limits()) -> ConversionJob {
        ConversionJob(input: folder.appending(path: "input.\(from.rawValue)"), inputFormat: from, output: to, folder: folder, limits: limits)
    }

    /// One second of a 440 Hz tone.
    func makeSound(_ format: FileFormat, rate: Double = 44_100, bits: Int = 16) throws {
        var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: 2]
        if format == .m4a {
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
        } else {
            settings.merge([AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: bits,
                            AVLinearPCMIsBigEndianKey: format == .aiff, AVLinearPCMIsFloatKey: false]) { $1 }
        }
        let file = try AVAudioFile(forWriting: job(format, format).input, settings: settings)
        let count = AVAudioFrameCount(rate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        buffer.frameLength = count
        let channels = try #require(buffer.floatChannelData)
        for frame in 0..<Int(count) {
            let value = Float(0.5 * sin(2 * .pi * 440 * Double(frame) / rate))
            channels[0][frame] = value
            channels[1][frame] = value
        }
        try file.write(from: buffer)
    }

    /// One second of moving colours, with or without sound.
    func makeMovie(_ format: FileFormat, sound: Bool) async throws {
        let silent = folder.appending(path: "silent.\(format.rawValue)")
        let writer = try AVAssetWriter(outputURL: silent, fileType: format == .mov ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame * 8), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        let target = job(format, format).input
        guard sound else { return try FileManager.default.moveItem(at: silent, to: target) }

        try makeSound(.m4a)
        let composition = AVMutableComposition()
        for (url, type) in [(silent, AVMediaType.video), (job(.m4a, .m4a).input, .audio)] {
            let asset = AVURLAsset(url: url)
            let source = try #require(try await asset.loadTracks(withMediaType: type).first)
            let track = try #require(composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)), of: source, at: .zero)
        }
        let session = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = target
        session.outputFileType = format == .mov ? .mov : .mp4
        await session.export()
        #expect(session.status == .completed)
    }

    /// Strength of the 440 Hz tone, about 0.25 for the sound made above.
    func tone(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData)[0]
        var (real, imaginary) = (0.0, 0.0)
        for frame in 0..<Int(buffer.frameLength) {
            let angle = 2 * .pi * 440 * Double(frame) / file.processingFormat.sampleRate
            real += Double(samples[frame]) * cos(angle)
            imaginary += Double(samples[frame]) * sin(angle)
        }
        return (real * real + imaginary * imaginary).squareRoot() / Double(buffer.frameLength)
    }
}

@Suite(.serialized) struct MediaTests {
    private let converter = MediaConverter()
    private static let sounds: [FileFormat] = [.wav, .m4a, .aiff]

    @Test(arguments: sounds, sounds) func soundSurvivesEveryPair(from: FileFormat, to: FileFormat) async throws {
        guard from != to else { return }
        let fixture = try MediaFixture()
        try fixture.makeSound(from)
        let job = fixture.job(from, to)
        try TypeValidation.validate(FileHandle(forReadingFrom: job.input), declared: from)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        try TypeValidation.validate(FileHandle(forReadingFrom: conversion.outputs[0]), declared: to)
        #expect(abs(try fixture.tone(conversion.outputs[0]) - 0.25) < 0.02)
    }

    @Test func highResolutionSoundIsKept() async throws {
        let fixture = try MediaFixture()
        try fixture.makeSound(.wav, rate: 96_000, bits: 24)
        let format = try AVAudioFile(forReading: try await converter.convert(fixture.job(.wav, .aiff)).outputs[0]).fileFormat
        #expect(format.sampleRate == 96_000)
        #expect(format.settings[AVLinearPCMBitDepthKey] as? Int == 24)
        try await converter.verify(try await converter.convert(fixture.job(.wav, .m4a)), for: fixture.job(.wav, .m4a))
    }

    @Test(arguments: [FileFormat.mov, .mp4], [true, false]) func moviesAreRepackedWithoutQualityLoss(from: FileFormat, sound: Bool) async throws {
        let fixture = try MediaFixture()
        try await fixture.makeMovie(from, sound: sound)
        let job = fixture.job(from, from == .mov ? .mp4 : .mov)
        try TypeValidation.validate(FileHandle(forReadingFrom: job.input), declared: from)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        #expect(!conversion.notices.contains(.videoReencoded))
        try TypeValidation.validate(FileHandle(forReadingFrom: conversion.outputs[0]), declared: job.output)

        let extraction = fixture.job(from, .m4a)
        if sound {
            let result = try await converter.convert(extraction)
            try await converter.verify(result, for: extraction)
            #expect(try fixture.tone(result.outputs[0]) > 0.2)
        } else {
            await #expect(throws: CodedError(.inputNoAudio)) { try await converter.convert(extraction) }
        }
    }

    @Test func limitsAndDamage() async throws {
        let fixture = try MediaFixture()
        try fixture.makeSound(.wav)
        var limits = Limits()
        limits.mediaSeconds = 0.5
        await #expect(throws: CodedError(.inputTooLong)) { try await converter.convert(fixture.job(.wav, .m4a, limits: limits)) }
        try fixture.makeSound(.m4a)
        let input = fixture.job(.m4a, .wav).input
        try Data(contentsOf: input).prefix(3_000).write(to: input)
        await #expect(throws: CodedError.self) {
            let job = fixture.job(.m4a, .wav)
            try await converter.verify(try await converter.convert(job), for: job)
        }
    }
}
