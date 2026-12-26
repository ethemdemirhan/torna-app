import AVFoundation
import FileSecurity
import Foundation
import ImageIO
import Observability
import Testing
@testable import Converters

/// The samples in `Samples` were recorded with the recorder of a web browser, so another program wrote them.
@Suite struct MovieTests {
    private let folder: URL
    private let cleaner: Cleaner

    private final class Cleaner {
        let folder: URL
        init(_ folder: URL) { self.folder = folder }
        deinit { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record("cleanup failed") } }
    }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        cleaner = Cleaner(folder)
    }

    private func sample(_ name: String) throws -> URL {
        let parts = name.split(separator: ".").map(String.init)
        return try #require(Bundle.module.url(forResource: parts[0], withExtension: parts[1], subdirectory: "Samples"))
    }

    private func run(_ input: URL, _ from: FileFormat, _ to: FileFormat, limits: Limits = Limits()) async throws -> (url: URL, notices: [ConversionNotice]) {
        try TypeValidation.validate(FileHandle(forReadingFrom: input), declared: from)
        let own = folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let job = ConversionJob(input: input, inputFormat: from, output: to, folder: own, limits: limits)
        let all: [any Converter] = [MediaConverter(), SoundConverter(), MatroskaConverter(), AnimationConverter()]
        let matching = all.filter { $0.supports(from, to: to) }
        #expect(matching.count == 1)
        let converter = try #require(matching.first)
        let conversion = try await converter.convert(job)
        try await converter.verify(conversion, for: job)
        // Helper files must not stay behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: own.path) == ["output-1.\(to.rawValue)"])
        try TypeValidation.validate(FileHandle(forReadingFrom: conversion.outputs[0]), declared: to)
        return (conversion.outputs[0], conversion.notices)
    }

    /// Sixty frames of a moving bar, with a tone when wanted. Complete pictures come once a second.
    private func movie(_ name: String, codec: AVVideoCodecType = .h264, sound: AudioFormatID? = kAudioFormatMPEG4AAC, transform: CGAffineTransform = .identity) async throws -> URL {
        let url = folder.appending(path: name)
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 192])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 192])
        writer.add(input)
        var tone: AVAssetWriterInput?
        if let sound {
            var settings: [String: Any] = [AVFormatIDKey: sound, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1]
            if sound == kAudioFormatLinearPCM {
                settings.merge([AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]) { $1 }
            }
            if sound == kAudioFormatAppleLossless { settings[AVEncoderBitDepthHintKey] = 16 }
            let added = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            writer.add(added)
            tone = added
        }
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        // The writer decides which of both it needs next.
        var (frame, tones) = (0, 0)
        while frame < 60 || tone != nil && tones < 60 {
            if let tone, tones < 60, tone.isReadyForMoreMediaData {
                #expect(tone.append(try Self.tone(tones)))
                tones += 1
                if tones == 60 { tone.markAsFinished() }
            }
            guard frame < 60, input.isReadyForMoreMediaData else {
                try await Task.sleep(for: .milliseconds(1))
                continue
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let start = try #require(CVPixelBufferGetBaseAddress(pixels)), row = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<192 {
                memset(start + y * row, 30, row)
                memset(start + y * row + frame * 16, 220, 160)
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
            frame += 1
            if frame == 60 { input.markAsFinished() }
        }
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }

    /// 1600 samples, as long as one picture at 30 pictures a second.
    private static func tone(_ number: Int) throws -> CMSampleBuffer {
        let values = (0..<1_600).map { Int16(8_000 * sin(2 * .pi * 440 * Double(number * 1_600 + $0) / 48_000)) }
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 3_200, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 3_200, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let buffer = try #require(block)
        values.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { CMBlockBufferReplaceDataBytes(with: base, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: 3_200) }
        }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: buffer, formatDescription: try #require(format), sampleCount: 1_600,
            presentationTimeStamp: CMTime(value: Int64(number * 1_600), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return try #require(sample)
    }

    /// Brightness of the pixels of every shown frame and the time of the frame.
    private func pictures(_ url: URL) async throws -> [(time: Double, bytes: Data)] {
        let info = try await MediaInfo(MediaConverter.asset(url), failure: .inputDamaged)
        let output = AVAssetReaderTrackOutput(track: try #require(info.videoTrack), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        let reader = try AVAssetReader(asset: info.asset)
        reader.add(output)
        #expect(reader.startReading())
        var result: [(Double, Data)] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let start = try #require(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)), row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
            var bytes = Data()
            for y in 0..<CVPixelBufferGetHeight(pixels) { bytes += Data(bytes: start + y * row, count: CVPixelBufferGetWidth(pixels)) }
            result.append((CMSampleBufferGetPresentationTimeStamp(buffer).seconds, bytes))
        }
        #expect(reader.status == .completed, "\(result.count) pictures, \(String(describing: reader.error))")
        return result
    }

    private func sounds(_ url: URL) async throws -> [Float] {
        let info = try await MediaInfo(MediaConverter.asset(url), failure: .inputDamaged)
        let track = try #require(info.audioTrack)
        return try await OwnThread.run {
            var all: [Float] = []
            try MediaRender.read(info.asset, track, rate: 48_000, channels: 1, seconds: info.seconds, progress: { _ in }) { all += $0 }
            return all
        }
    }

    // MARK: MKV

    @Test(arguments: [AVVideoCodecType.h264, .hevc]) func movingToMKVAndBackChangesNothing(_ codec: AVVideoCodecType) async throws {
        let source = try await movie("a.mov", codec: codec)
        let packed = try await run(source, .mov, .mkv)
        #expect(packed.notices.isEmpty)
        let back = try await run(packed.url, .mkv, .mov)
        #expect(back.notices.isEmpty)
        let (before, after) = (try await pictures(source), try await pictures(back.url))
        #expect(before.count == 60 && before.map(\.bytes) == after.map(\.bytes))
        #expect(zip(before, after).allSatisfy { abs($0.time - $1.time) < 0.002 })
        // The same samples at the same time. Whole milliseconds may move them a little.
        let (first, second) = (try await sounds(source), try await sounds(back.url))
        func difference(_ shift: Int) -> Float { (10_000..<80_000).map { abs(first[$0] - second[$0 + shift]) }.max() ?? 1 }
        let error = difference(0)
        #expect(abs(first.count - second.count) <= 2_048 && error < 0.02, "\(first.count) \(second.count) \(error), moved by \((-2_400...2_400).first { difference($0) < 0.02 } ?? .max)")
    }

    @Test func otherKindsOfSoundAndTurnedPictures() async throws {
        let turned = try await run(try await movie("a.mov", transform: CGAffineTransform(rotationAngle: .pi / 2)), .mov, .mkv)
        #expect(turned.notices == [.videoReencoded])
        let track = try #require(try MatroskaFile(turned.url, limits: Limits()).video)
        #expect(track.width == 192 && track.height == 320)
        // Only the sound has to change.
        let lossless = try await run(try await movie("b.mov", sound: kAudioFormatAppleLossless), .mov, .mkv)
        #expect(lossless.notices.isEmpty)
        let plain = try await run(try await movie("c.mov", sound: kAudioFormatLinearPCM), .mov, .mkv)
        #expect(try MatroskaFile(plain.url, limits: Limits()).audio?.codec == "A_PCM/INT/LIT")
        for url in [lossless.url, plain.url] { #expect(try await sounds(try await run(url, .mkv, .mp4).url).count > 90_000) }
        let silent = try await run(try await movie("d.mov", codec: .proRes422, sound: nil), .mov, .mkv)
        #expect(silent.notices == [.videoReencoded])
        #expect(try MatroskaFile(silent.url, limits: Limits()).audio == nil)
    }

    /// Players jump with this list, so every place in it must be the start of a cluster of that time.
    @Test func placesForJumpingAreRight() async throws {
        let data = try Data(contentsOf: try await run(try await movie("a.mp4"), .mp4, .mkv).url)
        let segment = try #require(data.range(of: MatroskaWriter.name(Matroska.segment))).upperBound + 8
        let cues = try #require(data.range(of: MatroskaWriter.name(Matroska.cues), options: .backwards)).upperBound
        var count = 0
        var position = cues
        while let entry = data.range(of: Data([0xBB]), in: position..<data.count) {
            // BB size B3 size time B7 size F7 81 track F1 size place
            let timeLength = Int(data[entry.upperBound + 2] & 0x7F), timeStart = entry.upperBound + 3
            let time = data[timeStart..<timeStart + timeLength].reduce(0) { $0 << 8 | Int($1) }
            let placeStart = timeStart + timeLength + 5, length = Int(data[placeStart + 1] & 0x7F)
            #expect(data[placeStart] == 0xF1)
            let place = data[placeStart + 2..<placeStart + 2 + length].reduce(0) { $0 << 8 | Int($1) }
            let cluster = data[(segment + place)...]
            #expect(cluster.starts(with: MatroskaWriter.name(Matroska.cluster)))
            #expect(cluster.prefix(30).range(of: MatroskaWriter.unsigned(Matroska.time, time)) != nil, "\(time)")
            count += 1
            position = placeStart + 2 + length
        }
        #expect(count >= 1)
    }

    // MARK: Samples of another program

    @Test(arguments: ["vp9.webm", "avc.mkv"]) func recordingsOfBrowsersAreRead(_ name: String) async throws {
        let url = try sample(name)
        let from: FileFormat = name.hasSuffix("webm") ? .webm : .mkv
        let file = try MatroskaFile(url, limits: Limits())
        for output in FormatCatalog.outputs(for: from) {
            let result = try await run(url, from, output)
            if [.mp4, .mov].contains(output) {
                #expect(result.notices == (from == .webm ? [.videoReencoded] : []), "\(output)")
                let pictures = try await pictures(result.url)
                #expect(abs(pictures.count - (file.video?.frames.count ?? 0)) <= 1, "\(pictures.count)")
                // The recording is a square that moves over changing colours, so neighbours differ.
                #expect(pictures[5].bytes != pictures[20].bytes)
            }
            if output == .m4a {
                let samples = try await sounds(result.url)
                let crossings = zip(samples.dropFirst(24_000), samples.dropFirst(24_001)).prefix(48_000).count { $0 < 0 && $1 >= 0 }
                #expect(abs(crossings - 440) < 4, "\(crossings)")
            }
        }
    }

    @Test func unknownCodecsAreNamed() async throws {
        let old = try sample("vp8.webm")
        await #expect(throws: CodedError(.inputCodecUnsupported)) { try await run(old, .webm, .mp4) }
        // Its sound can still be saved.
        #expect(try await sounds(try await run(old, .webm, .m4a).url).count > 90_000)
    }

    @Test func webmHasToNameItself() throws {
        let handle = try FileHandle(forReadingFrom: sample("avc.mkv"))
        #expect(throws: CodedError(.inputTypeMismatch)) { try TypeValidation.validate(handle, declared: .webm) }
    }

    @Test func previewsReadOnlyTheBeginning() async throws {
        for (name, format) in [("vp9.webm", FileFormat.webm), ("avc.mkv", .mkv)] {
            let job = ConversionJob(input: try sample(name), inputFormat: format, output: .png, folder: folder)
            let info = try await MediaInfo(MediaConverter.asset(MatroskaConverter.preview(job)), failure: .inputDamaged)
            #expect(info.size == CGSize(width: 320, height: 180))
            try FileManager.default.removeItem(at: folder.appending(path: "repacked.mov"))
        }
    }

    // MARK: Structure

    private func element(_ id: UInt32, _ content: Data) -> Data { MatroskaWriter.element(id, content) }
    private func number(_ id: UInt32, _ value: Int) -> Data { MatroskaWriter.unsigned(id, value) }

    private func file(track: Data = Data(), blocks: Data, ending: Data = Data()) throws -> URL {
        let sound = number(0xD7, 1) + number(0x83, 2) + MatroskaWriter.text(0x86, "A_TEST") + number(0x23E383, 20_000_000)
            + element(0xE1, MatroskaWriter.decimal(0xB5, 48_000)) + track
        let content = element(Matroska.info, number(0x2AD7B1, 1_000_000)) + element(Matroska.tracks, element(0xAE, sound))
            + element(Matroska.cluster, number(Matroska.time, 100) + blocks) + ending
        let url = folder.appending(path: UUID().uuidString)
        try (element(Matroska.header, MatroskaWriter.text(0x4282, "matroska")) + element(Matroska.segment, content)).write(to: url)
        return url
    }

    @Test func packedBlocksAreTakenApart() throws {
        let parts = [Data(repeating: 1, count: 300), Data(repeating: 2, count: 10), Data(repeating: 3, count: 40)]
        let all = parts.reduce(Data(), +)
        func block(_ flags: UInt8, _ sizes: [UInt8], _ content: Data) -> Data { element(Matroska.simpleBlock, Data([0x81, 0, 5, 0x80 | flags, 2] + sizes) + content) }
        // Differences are stored with an offset of half their range: 300, then 10 - 300.
        for (flags, sizes, content) in [(UInt8(2), [UInt8(255), 45, 10], all), (6, [0x41, 0x2C, 0x5E, 0xDD], all), (4, [], Data(repeating: 7, count: 90))] {
            let track = try #require(try MatroskaFile(file(blocks: block(flags, sizes, content)), limits: Limits()).audio)
            #expect(track.frames.map(\.length) == (flags == 4 ? [30, 30, 30] : [300, 10, 40]), "\(flags)")
            #expect(track.frames.map(\.time) == [105_000_000, 125_000_000, 145_000_000])
        }
        let group = element(Matroska.blockGroup, element(Matroska.block, Data([0x81, 0xFF, 0xFF, 0, 9])) + number(0xFB, 1))
        let prefix = element(0x6D80, element(0x6240, element(0x5034, number(0x4254, 3) + element(0x4255, Data([5, 6])))))
        let file = try MatroskaFile(file(track: prefix, blocks: group), limits: Limits())
        let track = try #require(file.audio), frame = try #require(track.frames.first)
        #expect(frame.time == 99_000_000 && !frame.isKey && file.content(frame, track) == Data([5, 6, 9]))
    }

    /// Found by `DamagedFileTests`: the system never answers when it is asked for a picture of this file.
    @Test(.timeLimit(.minutes(1))) func undecodableMoviesEnd() async throws {
        var limits = Limits()
        limits.frameSeconds = 1
        let started = ContinuousClock.now
        await #expect(throws: CodedError(.inputDamaged)) { try await run(try sample("stalls.mov"), .mov, .gif, limits: limits) }
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    /// The tools read picture and sound at the same time, and neither may keep the other waiting.
    @Test(.timeLimit(.minutes(1))) func undecodableMoviesEndInToolsToo() async throws {
        let info = try await MediaInfo(MediaConverter.asset(try sample("stalls.mov")), failure: .inputDamaged)
        let timeline = try MediaTools.timeline([.init(info: info, span: nil)], sound: true)
        let composition = try await MediaTools.upright(timeline, info, info.size)
        var render = MediaRender(
            timeline: timeline, audioTrack: try await timeline.loadTracks(withMediaType: .audio).first,
            videoTrack: try await timeline.loadTracks(withMediaType: .video).first, seconds: info.seconds)
        render.picture = .movie(composition, .init(bitRate: 500_000, isHEVC: false))
        render.sound = .init(rate: 44_100, channels: 2)
        render.frameSeconds = 1
        let started = ContinuousClock.now
        await #expect(throws: CodedError(.inputDamaged)) {
            try await render.write(to: folder.appending(path: "stalled.mp4"), as: .mp4, progress: { _ in })
        }
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    /// Numbers of the file at the edge of what fits must not end the service.
    @Test func hugeNumbersAreRefused() throws {
        let block = element(Matroska.simpleBlock, Data([0x81, 0x7F, 0xFF, 0x80, 1]))
        let late = number(Matroska.time, .max) + block
        #expect(throws: CodedError(.inputDamaged)) { try MatroskaFile(file(blocks: late), limits: Limits()) }
        let shape = number(0xD7, 2) + number(0x83, 1) + MatroskaWriter.text(0x86, "V_VP9")
            + element(0xE0, number(0xB0, 160) + number(0xBA, 96) + number(0x54B0, .max) + number(0x54BA, .max))
        let content = element(Matroska.tracks, element(0xAE, shape))
            + element(Matroska.cluster, number(Matroska.time, 0) + element(Matroska.simpleBlock, Data([0x82, 0, 0, 0x80, 1])))
        let url = folder.appending(path: UUID().uuidString)
        try (element(Matroska.header, MatroskaWriter.text(0x4282, "webm")) + element(Matroska.segment, content)).write(to: url)
        #expect(throws: CodedError(.inputDamaged)) { try MatroskaFile(url, limits: Limits()) }
    }

    @Test func decodingComesBeforeShowing() {
        // The order in the file is the order of decoding: 0, 3, 1, 2.
        let times = [0, 90, 30, 60, 180, 120, 150]
        let decoded = MatroskaRepacker.decodeTimes(times)
        #expect(decoded == decoded.sorted() && Set(decoded).count == times.count)
        #expect(zip(decoded, times).allSatisfy { $0 <= $1 })
    }

    @Test func protectedAndPackedTracksAreRefused() async throws {
        let block = element(Matroska.simpleBlock, Data([0x81, 0, 0, 0x80, 1, 2, 3]))
        for (encoding, code) in [(element(0x5035, Data()), ErrorCode.inputProtected), (element(0x5034, number(0x4254, 0)), .inputCodecUnsupported)] {
            let url = try file(track: element(0x6D80, element(0x6240, encoding)), blocks: block)
            await #expect(throws: CodedError(code)) { try await run(url, .mkv, .m4a) }
        }
        await #expect(throws: CodedError(.inputCodecUnsupported)) { try await run(file(blocks: block), .mkv, .m4a) }
        var limits = Limits()
        limits.mediaSeconds = 0.05
        await #expect(throws: CodedError(.inputTooLong)) { try await run(file(blocks: block), .mkv, .m4a, limits: limits) }
    }

    @Test(arguments: ["vp9.webm", "avc.mkv"]) func damagedFilesEndWithAnError(_ name: String) async throws {
        let whole = try Data(contentsOf: sample(name))
        let url = folder.appending(path: "damaged")
        for length in [3, 40, 200, 5_000] {
            try whole.prefix(length).write(to: url)
            #expect(throws: CodedError(.inputDamaged)) { try MatroskaFile(url, limits: Limits()) }
        }
        var random = SystemRandomNumberGenerator()
        for round in 0..<400 {
            var data = whole
            for _ in 0..<8 { data[Int.random(in: 0..<(round % 2 == 0 ? 600 : data.count), using: &random)] = UInt8.random(in: 0...255, using: &random) }
            try data.write(to: url)
            do {
                let file = try MatroskaFile(url, limits: Limits())
                for track in file.tracks { for frame in track.frames { _ = file.content(frame, track) } }
                // The parts of macOS behind it take longer, so they see only some.
                if round < 24 {
                    let target = folder.appending(path: "\(round).mov")
                    try await MatroskaRepacker.repack(file, to: target) { _ in }
                }
            } catch { #expect(error is CodedError, "\(error)") }
        }
    }

    // MARK: AVI

    private func chunk(_ name: String, _ content: Data) -> Data {
        Data(name.utf8) + little(content.count, 4) + content + Data(count: content.count % 2)
    }

    /// Pictures of the kind JPEG and plain sound, as old cameras wrote them.
    func avi(codec: String = "MJPG") throws -> URL {
        let frames = try (0..<20).map { index in
            let context = try #require(CGContext(
                data: nil, width: 160, height: 96, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(red: Double(index) / 20, green: 0.5, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 96))
            let data = NSMutableData()
            let target = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
            #expect(CGImageDestinationFinalize(target))
            return data as Data
        }
        let tone = (0..<800).reduce(into: Data()) { data, index in
            let angle: Double = 2 * Double.pi * 440 * Double(index) / 8_000
            data += little(Int(8_000 * sin(angle)) & 0xFFFF, 2)
        }
        func stream(_ kind: String, _ handler: String, scale: Int, rate: Int, length: Int, size: Int) -> Data {
            joined(Data(kind.utf8), Data(handler.utf8), Data(count: 12), little(scale, 4), little(rate, 4), little(0, 4), little(length, 4), little(20_000, 4), little(-1 & 0xFFFF_FFFF, 4), little(size, 4), Data(count: 8))
        }
        let picture = joined(little(40, 4), little(160, 4), little(96, 4), little(1, 2), little(24, 2), Data(codec.utf8), little(160 * 96 * 3, 4), Data(count: 16))
        let sound = joined(little(1, 2), little(1, 2), little(8_000, 4), little(16_000, 4), little(2, 2), little(16, 2))
        let main = joined(little(100_000, 4), little(200_000, 4), little(0, 4), little(0x10, 4), little(20, 4), little(0, 4), little(2, 4), little(20_000, 4), little(160, 4), little(96, 4), Data(count: 16))
        func list(_ name: String, _ content: Data) -> Data { chunk("LIST", Data(name.utf8) + content) }
        let first = list("strl", chunk("strh", stream("vids", codec, scale: 1, rate: 10, length: 20, size: 0)) + chunk("strf", picture))
        let second = list("strl", chunk("strh", stream("auds", "\0\0\0\0", scale: 1, rate: 8_000, length: 16_000, size: 2)) + chunk("strf", sound))
        var (content, index) = (Data(), Data())
        for frame in frames {
            for (name, data) in [("00dc", frame), ("01wb", tone)] {
                index += joined(Data(name.utf8), little(0x10, 4), little(content.count + 4, 4), little(data.count, 4))
                content += chunk(name, data)
            }
        }
        let url = folder.appending(path: "\(UUID().uuidString).avi")
        try chunk("RIFF", joined(Data("AVI ".utf8), list("hdrl", chunk("avih", main) + first + second), list("movi", content), chunk("idx1", index))).write(to: url)
        return url
    }

    @Test func oldMoviesAreConverted() async throws {
        let url = try avi()
        for output in FormatCatalog.outputs(for: .avi) {
            let result = try await run(url, .avi, output)
            if output == .mp4 { #expect(result.notices == [.videoReencoded]) }
        }
        let strange = try avi(codec: "XYZ1")
        await #expect(throws: CodedError.self) { try await run(strange, .avi, .mp4) }
    }

    // MARK: GIF

    @Test func moviesBecomeAnimationsAndBack() async throws {
        let animated = try await run(try await movie("a.mp4"), .mp4, .gif)
        #expect(animated.notices == [.animationReduced])
        let animation = try Animation(animated.url, Limits())
        #expect(animation.size == CGSize(width: 320, height: 192) && animation.delays.count == 25 && abs(animation.seconds - 2) < 0.05)
        // The bar moves to the right.
        func bar(_ index: Int) throws -> Int {
            let image = try #require(CGImageSourceCreateImageAtIndex(animation.source, index, nil))
            let context = try #require(CGContext(data: nil, width: 320, height: 192, bitsPerComponent: 8, bytesPerRow: 320, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 192))
            let row = Data(bytes: try #require(context.data) + 320 * 90, count: 320)
            return row.firstIndex { $0 > 128 } ?? -1
        }
        #expect(try bar(3) < (try bar(12)) && (try bar(12)) < (try bar(22)))
        for output in [FileFormat.mp4, .mov] {
            let movie = try await run(animated.url, .gif, output)
            #expect(try await pictures(movie.url).count == 25)
        }
        let turned = try await run(try await movie("b.mov", transform: CGAffineTransform(rotationAngle: .pi / 2)), .mov, .gif)
        #expect(try Animation(turned.url, Limits()).size == CGSize(width: 192, height: 320))
    }

    @Test func pausesOfAnimationsStay() async throws {
        let url = folder.appending(path: "a.gif")
        let target = try #require(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, 3, nil))
        for (index, delay) in [0.5, 0.0, 1.5].enumerated() {
            let context = try #require(CGContext(data: nil, width: 31, height: 17, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 8 * (index + 1), height: 17))
            CGImageDestinationAddImage(target, try #require(context.makeImage()), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(target))
        let frames = try await pictures(try await run(url, .gif, .mp4).url)
        try #require(frames.count == 3)
        #expect(abs(frames[1].time - 0.5) < 0.01 && abs(frames[2].time - 0.6) < 0.01)
        // Transparent parts are white.
        #expect((frames[0].bytes.last ?? 0) > 225)
    }
}
