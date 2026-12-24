import AVFoundation
import FileSecurity
import Foundation
import Observability
import Testing
@testable import Converters

private final class SoundBench {
    static let formats: [FileFormat] = [.wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus]
    let folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }

    /// Half a second with a header that `AVAudioFile` would not write.
    func recording(channels: Int = 1, bits: Int = 16, rate: Int, stated: Int? = nil) throws -> URL {
        let bytes = (bits + 7) / 8
        let sound = (0..<rate / 2).reduce(into: Data()) { data, frame in
            let value = Int(sin(Double(frame) * 2_000 / Double(rate)) * Double(1 << (8 * bytes - 2)))
            for _ in 0..<channels { data += little(value, bytes) }
        }
        let shown = stated ?? rate
        let format = joined(
            little(1, 2), little(channels, 2), little(shown, 4), little(shown * channels * bytes, 4), little(channels * bytes, 2), little(bits, 2))
        let url = folder.appending(path: "\(UUID().uuidString).wav")
        try joined(
            Data("RIFF".utf8), little(36 + sound.count, 4), Data("WAVEfmt ".utf8), little(16, 4), format, Data("data".utf8),
            little(sound.count, 4), sound).write(to: url)
        return url
    }

    /// Silence for half a second, then a 440 Hz tone.
    func wave(rate: Double = 44_100, channels: Int = 2, bits: Int = 16, seconds: Double = 1.3) throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).wav")
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: bits, AVLinearPCMIsFloatKey: false]
        if channels == 6 {
            let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
            settings[AVChannelLayoutKey] = Data(bytes: layout.layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let count = Int(rate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let samples = try #require(buffer.floatChannelData)
        for channel in 0..<channels {
            for frame in 0..<count {
                samples[channel][frame] = Double(frame) < rate / 2 ? 0 : Float(0.5 * sin(2 * .pi * 440 * Double(frame) / rate))
            }
        }
        try file.write(from: buffer)
        return url
    }

    func convert(_ input: URL, _ from: FileFormat, _ to: FileFormat, limits: Limits = Limits(), quality: Double? = nil) async throws -> Conversion {
        let place = folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let job = ConversionJob(input: input, inputFormat: from, output: to, folder: place, limits: limits, quality: quality)
        let converter: any Converter = SoundConverter().supports(from, to: to) ? SoundConverter() : MediaConverter()
        try TypeValidation.validate(FileHandle(forReadingFrom: input), declared: from)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        try TypeValidation.validate(FileHandle(forReadingFrom: conversion.outputs[0]), declared: to)
        #expect(try FileManager.default.contentsOfDirectory(atPath: place.path).count == 1, "no helper file stays")
        return conversion
    }

    func samples(_ url: URL) throws -> (values: [Float], rate: Double, channels: Int) {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try #require(buffer.floatChannelData)
        return (Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength))), file.processingFormat.sampleRate,
                Int(file.processingFormat.channelCount))
    }

    /// The tone has its strength, and starts and ends where it should.
    func expectTone(_ url: URL, seconds: Double = 1.3, _ note: Comment) throws {
        let (values, rate, _) = try samples(url)
        #expect(abs(Double(values.count) / rate - seconds) < 0.06, note)
        let start = Double(try #require(values.firstIndex { abs($0) > 0.2 })) / rate
        #expect(abs(start - 0.5) < 0.01, "\(note.rawValue) starts at \(start)")
        let part = values[Int(0.7 * rate)..<Int(1.1 * rate)]
        let power = (part.reduce(0) { $0 + $1 * $1 } / Float(part.count)).squareRoot()
        #expect(abs(power - 0.354) < 0.03, "\(note.rawValue) has \(power)")
    }
}

@Suite struct DamagedSoundTests {
    /// Recorders write such files, and the system ends the process when it is not told where the channels belong.
    @Test(arguments: [(4, 16, 44_100), (3, 24, 48_000), (2, 20, 44_100), (1, 16, 384_000), (2, 16, 4_000)])
    func unusualRecordingsAreConverted(channels: Int, bits: Int, rate: Int) async throws {
        let bench = try SoundBench()
        let url = try bench.recording(channels: channels, bits: bits, rate: rate)
        let job = ConversionJob(input: url, inputFormat: .wav, output: .aiff, folder: bench.folder)
        let conversion = try await MediaConverter().convert(job)
        try await MediaConverter().verify(conversion, for: job)
        let file = try AVAudioFile(forReading: conversion.outputs[0])
        #expect(Int(file.fileFormat.channelCount) == channels)
        #expect(abs(Double(file.length) / file.fileFormat.sampleRate - 0.5) < 0.02)
    }

    /// The mixer of the system ends the process when it has to lower a rate more than 64 times.
    @Test(arguments: [4_000, 384_000, 705_600, 768_000]) func unusualRatesReachEveryFormat(rate: Int) async throws {
        let bench = try SoundBench()
        let url = try bench.recording(rate: rate)
        #expect(try await !PreviewRenderer.render(ConversionJob(input: url, inputFormat: .wav, output: .png, folder: bench.folder)).isEmpty)
        for output in [FileFormat.m4a, .mp3, .flac, .ogg, .opus] {
            await #expect(throws: Never.self, "\(output)") { _ = try await bench.convert(url, .wav, output) }
        }
        let info = try await MediaInfo(MediaConverter.asset(url), failure: .inputDamaged)
        let low = try await MediaInfo(MediaConverter.asset(try bench.recording(rate: 8_000)), failure: .inputDamaged)
        let sound = try #require(MediaTools.sound([.init(info: low, span: nil), .init(info: info, span: nil)], .mp4))
        #expect(Double(rate) / sound.rate <= 64)
    }

    /// Found by `DamagedFileTests`.
    @Test func impossibleRatesAreDamage() async throws {
        let bench = try SoundBench()
        let url = try bench.recording(rate: 8_000, stated: 2_113_152)
        let job = ConversionJob(input: url, inputFormat: .wav, output: .png, folder: bench.folder)
        await #expect(throws: CodedError(.inputDamaged)) { try await PreviewRenderer.render(job) }
    }

    @Test func soundAloneIsNoAnimation() async throws {
        let bench = try SoundBench()
        let sound = try await bench.convert(bench.wave(), .wav, .m4a).outputs[0]
        let job = ConversionJob(input: sound, inputFormat: .mp4, output: .gif, folder: bench.folder)
        await #expect(throws: CodedError(.inputDamaged)) { try await AnimationConverter().convert(job) }
    }
}

@Suite struct SoundQualityTests {
    @Test(arguments: [FileFormat.mp3, .ogg, .opus]) func lowerQualityMakesSmallerSounds(_ output: FileFormat) async throws {
        let bench = try SoundBench()
        for channels in [1, 2] {
            let input = try bench.wave(channels: channels, seconds: 4)
            var sizes: [Int] = []
            for quality in [0.1, 0.8, 1.0] {
                sizes.append(try Data(contentsOf: try await bench.convert(input, .wav, output, quality: quality).outputs[0]).count)
            }
            #expect(sizes[0] < sizes[1] && sizes[1] <= sizes[2], "\(sizes)")
        }
    }
}

@Suite struct SoundTests {
    @Test(arguments: SoundBench.formats) func everyPairKeepsTheSound(_ from: FileFormat) async throws {
        let bench = try SoundBench()
        let wave = try bench.wave()
        let input = from == .wav ? wave : try await bench.convert(wave, .wav, from).outputs[0]
        for to in SoundBench.formats where to != from {
            let conversion = try await bench.convert(input, from, to)
            #expect(conversion.notices.isEmpty)
            try bench.expectTone(conversion.outputs[0], "\(from) to \(to)")
        }
    }

    @Test(arguments: [8_000.0, 22_050, 48_000, 96_000, 192_000], [1, 2]) func everyRateWorks(rate: Double, channels: Int) async throws {
        let bench = try SoundBench()
        let input = try bench.wave(rate: rate, channels: channels, bits: 24)
        for format in [FileFormat.mp3, .flac, .opus, .m4a] {
            let output = try await bench.convert(input, .wav, format).outputs[0]
            try bench.expectTone(output, "\(rate) \(channels) \(format)")
            let result = try bench.samples(output)
            #expect(result.channels == channels)
            if format == .flac {
                #expect(result.rate == rate)
                // Lossless, so nothing but rounding may differ.
                let source = try bench.samples(input).values
                #expect(zip(source, result.values).allSatisfy { abs($0 - $1) < 1 / 4_000_000 }, "24 bits stay 24 bits")
            }
        }
    }

    /// More files than processor cores. This once stopped for ever.
    @Test(.timeLimit(.minutes(1))) func manyFilesAtOnce() async throws {
        let bench = try SoundBench()
        let input = try await bench.convert(try bench.wave(), .wav, .m4a).outputs[0]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<30 {
                group.addTask {
                    let own = try SoundBench()
                    _ = try await own.convert(input, .m4a, [.wav, .mp3, .flac][index % 3])
                }
            }
            try await group.waitForAll()
        }
    }

    /// macOS never runs a thread that was cancelled before its start, so nobody would answer.
    @Test(.timeLimit(.minutes(1))) func cancellingBeforeTheStartEndsToo() async throws {
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            try await OwnThread.run { () -> Void in Issue.record("cancelled work must not run") }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(arguments: [FileFormat.wav, .flac]) func cancellingReachesTheThread(_ input: FileFormat) async throws {
        let bench = try SoundBench()
        // Takes about ten seconds or more when it is not cancelled. The limit leaves room for a busy computer.
        let long = try bench.wave(seconds: 600)
        let source = input == .wav ? long : try await bench.convert(long, .wav, input).outputs[0]
        let task = Task { try await bench.convert(source, input, .mp3) }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let started = ContinuousClock.now
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    @Test func surroundSoundBecomesStereo() async throws {
        let bench = try SoundBench()
        for format in [FileFormat.mp3, .opus, .flac] {
            let conversion = try await bench.convert(try bench.wave(channels: 6), .wav, format)
            #expect(conversion.notices == [.soundReduced])
            #expect(try bench.samples(conversion.outputs[0]).channels == 2)
        }
    }

    @Test func textsTravelWithTheSound() async throws {
        let bench = try SoundBench()
        let place = bench.folder.appending(path: "tagged.mp3")
        let tags = SoundTags(title: "Şarkı 🎵", artist: "Ece", album: "Göl")
        let source = try SoundFile(try await bench.convert(try bench.wave(), .wav, .mp3).outputs[0], limits: Limits())
        let writer = try MP3Writer(place, rate: 44_100, channels: 2, tags: tags)
        let pipe = SoundPipe(writer)
        try source.read(progress: { _ in }, pipe.write)
        try pipe.finish()
        #expect(try SoundFile(place, limits: Limits()).tags == tags)
        for format in [FileFormat.opus, .ogg, .m4a] {
            let conversion = try await bench.convert(place, .mp3, format)
            #expect(conversion.notices.isEmpty, "\(format)")
            let back = try await bench.convert(conversion.outputs[0], format, .mp3)
            #expect(try SoundFile(back.outputs[0], limits: Limits()).tags == tags, "\(format)")
        }
        for format in [FileFormat.wav, .flac] { #expect(try await bench.convert(place, .mp3, format).notices == [.metadataDropped]) }
    }

    /// Every page has to carry the right checksum, numbers without gaps, and one start and one end.
    @Test func pagesOfOpusFilesAreValid() async throws {
        let bench = try SoundBench()
        let data = try Data(contentsOf: try await bench.convert(try bench.wave(seconds: 7.7), .wav, .opus).outputs[0])
        var (position, pages, flags, last) = (0, 0, [UInt8](), UInt64(0))
        while position < data.count {
            let count = Int(data[position + 26])
            let size = 27 + count + data[position + 27..<position + 27 + count].reduce(0) { $0 + Int($1) }
            var page = Data(data[position..<position + size])
            func number(_ at: Int, _ length: Int) -> UInt64 { (0..<length).reduce(0) { $0 | UInt64(page[at + $1]) << (8 * $1) } }
            let (stored, granule) = (number(22, 4), number(6, 8))
            #expect(number(18, 4) == pages && granule >= last)
            last = granule
            flags.append(page[5])
            page.replaceSubrange(22..<26, with: Data(count: 4))
            #expect(UInt64(OggChecksum.value(page)) == stored)
            position += size
            pages += 1
        }
        #expect(flags.first == 2 && flags.last == 4 && flags.dropFirst().dropLast().allSatisfy { $0 == 0 })
        #expect(last == 312 + UInt64(7.7 * 48_000))
    }

    @Test(arguments: [FileFormat.mp3, .flac]) func cutFilesAreRefused(_ format: FileFormat) async throws {
        let bench = try SoundBench()
        let whole = try Data(contentsOf: try await bench.convert(try bench.wave(seconds: 8), .wav, format).outputs[0])
        let cut = bench.folder.appending(path: "cut.\(format.rawValue)")
        try whole.prefix(whole.count / 2).write(to: cut)
        await #expect(throws: CodedError(.inputDamaged)) { try await bench.convert(cut, format, .wav) }
    }

    @Test(arguments: SoundFile.formats) func damageAndLimits(_ format: FileFormat) async throws {
        let bench = try SoundBench()
        let whole = try await bench.convert(try bench.wave(), .wav, format).outputs[0]
        var limits = Limits()
        limits.mediaSeconds = 1
        await #expect(throws: CodedError(.inputTooLong)) { try await bench.convert(whole, format, .wav, limits: limits) }
        // Whatever the damage does, there is either a valid result or an error with a code.
        let data = try Data(contentsOf: whole)
        var random = SystemRandomNumberGenerator()
        for round in 0..<12 {
            var broken = data
            for _ in 0..<20 { broken[Int.random(in: 40..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            if round % 3 == 0 { broken = broken.prefix(Int.random(in: 40..<data.count, using: &random)) }
            let file = bench.folder.appending(path: "broken\(round).\(format.rawValue)")
            try broken.write(to: file)
            do { _ = try await bench.convert(file, format, .wav) } catch { #expect(error is CodedError) }
        }
    }
}
