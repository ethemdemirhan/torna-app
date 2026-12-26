import AVFoundation
import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability

/// Decodes a timeline, changes picture and sound, and encodes both again.
/// Nothing of the source is copied unread, so no hidden part of it can end up in the result.
struct MediaRender: @unchecked Sendable {
    struct Encoding {
        var bitRate: Double
        var isHEVC: Bool
    }

    enum Picture {
        case none
        case movie(AVVideoComposition, Encoding)
        /// One picture for the whole time.
        case still(CGImage, Encoding)
        /// Every picture has its own length.
        case animation(Animation, CGSize, Encoding)
    }

    struct Sound {
        var filter = SoundFilter()
        var rate: Double
        var channels: Int
        /// For compressed results.
        var bitRate = 192_000.0
        /// For uncompressed results.
        var bits = 16
    }

    private static let stillFramesPerSecond: Int32 = 5
    let timeline: AVAsset
    let audioTrack: AVAssetTrack?
    let videoTrack: AVAssetTrack?
    let seconds: Double
    var picture = Picture.none
    var sound: Sound?
    var metadata: [AVMetadataItem] = []
    var frameSeconds = Limits().frameSeconds

    func write(to url: URL, as type: AVFileType, progress: @escaping @Sendable (Double) -> Void) async throws {
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: timeline)
            writer = try AVAssetWriter(outputURL: url, fileType: type)
        } catch { throw CodedError(.conversionFailed) }
        writer.metadata = metadata
        let stall = StallGuard(reader, seconds: frameSeconds)
        var pumps: [Pump] = []
        if let pump = try picturePump(reader, writer, stall, progress: progress) { pumps.append(pump) }
        // Only one of them reports, or the progress would jump.
        let silent: @Sendable (Double) -> Void = { _ in }
        if let pump = try soundPump(reader, writer, stall, type, progress: pumps.isEmpty ? progress : silent) { pumps.append(pump) }
        guard !pumps.isEmpty else { throw CodedError(.conversionFailed) }

        if !reader.outputs.isEmpty { guard reader.startReading() else { throw CodedError(.inputDamaged) } }
        guard writer.startWriting() else { throw CodedError(.conversionFailed) }
        writer.startSession(atSourceTime: .zero)
        do {
            try await Pump.run(pumps)
            guard reader.outputs.isEmpty || reader.status == .completed else { throw CodedError(.inputDamaged) }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 90_000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw CodedError(.conversionFailed) }
    }

    // MARK: Picture

    private func picturePump(
        _ reader: AVAssetReader, _ writer: AVAssetWriter, _ stall: StallGuard, progress: @escaping @Sendable (Double) -> Void
    ) throws -> Pump? {
        let size: CGSize
        let rate: Double
        let encoding: Encoding
        let next: () throws -> CMSampleBuffer?
        switch picture {
        case .none: return nil
        case .movie(let composition, let chosen):
            guard let videoTrack else { throw CodedError(.conversionFailed) }
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            output.videoComposition = composition
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CodedError(.conversionFailed) }
            reader.add(output)
            (size, rate, encoding) = (composition.renderSize, 1 / max(composition.frameDuration.seconds, 0.001), chosen)
            next = stall.reading(output)
        case .still(let image, let chosen):
            let pixels = try Self.pixelBuffer(image, CGSize(width: image.width, height: image.height))
            var frame: Int64 = 0
            let count = Int64(max(1, (seconds * Double(Self.stillFramesPerSecond)).rounded(.up)))
            (size, rate, encoding) = (CGSize(width: image.width, height: image.height), Double(Self.stillFramesPerSecond), chosen)
            next = {
                guard frame < count else { return nil }
                defer { frame += 1 }
                return try Self.sample(pixels, at: CMTime(value: frame, timescale: Self.stillFramesPerSecond))
            }
        case .animation(let animation, let target, let chosen):
            var index = 0
            var time = 0.0
            (size, rate, encoding) = (target, min(Double(animation.delays.count) / max(seconds, 0.001), 60), chosen)
            next = {
                guard index < animation.delays.count else { return nil }
                guard let image = CGImageSourceCreateImageAtIndex(animation.source, index, nil) else { throw CodedError(.inputDamaged) }
                defer {
                    time += animation.delays[index]
                    index += 1
                }
                return try Self.sample(Self.pixelBuffer(image, target), at: CMTime(seconds: time, preferredTimescale: 90_000))
            }
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: encoding.isHEVC ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(encoding.bitRate), AVVideoExpectedSourceFrameRateKey: Int(rate.rounded(.up)),
                AVVideoMaxKeyFrameIntervalDurationKey: 2],
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw CodedError(.conversionFailed) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw CodedError(.conversionFailed) }
        writer.add(input)
        return Pump(writer: writer, input: input, seconds: seconds, progress: progress, next: next)
    }

    private static func pixelBuffer(_ image: CGImage, _ size: CGSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, [
            kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer, let space = CGColorSpace(name: CGColorSpace.itur_709) else { throw CodedError(.conversionFailed) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw CodedError(.conversionFailed) }
        // Movies have no transparency.
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return buffer
    }

    private static func sample(_ pixels: CVPixelBuffer, at time: CMTime) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: stillFramesPerSecond), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard let format, CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { throw CodedError(.conversionFailed) }
        return sample
    }

    // MARK: Sound

    private func soundPump(
        _ reader: AVAssetReader, _ writer: AVAssetWriter, _ stall: StallGuard, _ type: AVFileType,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> Pump? {
        guard let sound, let audioTrack else { return nil }
        let output = Self.soundOutput([audioTrack], rate: sound.rate, channels: sound.channels)
        guard reader.canAdd(output) else { throw CodedError(.conversionFailed) }
        reader.add(output)
        let channels = sound.filter.outputChannels(sound.channels)
        let settings = Self.soundSettings(sound, channels, type)
        guard writer.canApply(outputSettings: settings, forMediaType: .audio) else { throw CodedError(.conversionFailed) }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw CodedError(.conversionFailed) }
        writer.add(input)
        let next = stall.reading(output, isLimited: false)
        return Pump(writer: writer, input: input, seconds: seconds, progress: progress) {
            guard let buffer = next() else { return nil }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            let changed = sound.filter.apply(
                try Self.samples(buffer), channels: sound.channels, start: time.seconds, rate: sound.rate)
            return try Self.sample(changed, channels: channels, rate: sound.rate, at: time)
        }
    }

    /// The mixer of the system ends the process when it has to lower a rate more than 64 times.
    static let steepest = 60.0
    /// The reader throws an exception that Swift cannot catch for any other rate.
    static let rates = 8_000.0...192_000.0

    /// 32-bit numbers from -1 to 1, all channels of a frame next to each other.
    static func soundOutput(_ tracks: [AVAssetTrack], rate: Double, channels: Int) -> AVAssetReaderAudioMixOutput {
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false])
        output.alwaysCopiesSampleData = false
        // Speech stays at its own pitch when it is played faster or slower.
        output.audioTimePitchAlgorithm = .spectral
        return output
    }

    static func soundSettings(_ sound: Sound, _ channels: Int, _ type: AVFileType) -> [String: Any] {
        var settings: [String: Any] = [AVSampleRateKey: sound.rate, AVNumberOfChannelsKey: channels]
        if type == .wav || type == .aiff {
            settings.merge([
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: sound.bits, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: type == .aiff]) { $1 }
        } else {
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVEncoderBitRateKey] = bitRate(near: sound.bitRate, rate: sound.rate, channels: channels)
        }
        return settings
    }

    /// The encoder refuses numbers that are not in its own list.
    static func bitRate(near wanted: Double, rate: Double, channels: Int) -> Int {
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1_024,
            mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)),
              let target = AVAudioFormat(streamDescription: &description),
              let rates = AVAudioConverter(from: source, to: target)?.applicableEncodeBitRates?.map(\.intValue).sorted(),
              let lowest = rates.first else { return 64_000 * channels }
        return rates.last { Double($0) <= wanted } ?? lowest
    }

    static func samples(_ buffer: CMSampleBuffer) throws -> [Float] {
        guard let data = CMSampleBufferGetDataBuffer(buffer) else { return [] }
        let count = CMBlockBufferGetDataLength(data) / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var isCopied = false
        let samples = [Float](unsafeUninitializedCapacity: count) { target, written in
            guard let start = target.baseAddress else { return }
            isCopied = CMBlockBufferCopyDataBytes(
                data, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: start) == noErr
            written = isCopied ? count : 0
        }
        guard isCopied else { throw CodedError(.conversionFailed) }
        return samples
    }

    private static func sample(_ samples: [Float], channels: Int, rate: Double, at time: CMTime) throws -> CMSampleBuffer {
        let frameBytes = UInt32(channels * MemoryLayout<Float>.size)
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: frameBytes, mFramesPerPacket: 1,
            mBytesPerFrame: frameBytes, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format)
        let length = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        guard let format, length > 0, CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              samples.withUnsafeBytes({ bytes in
                  bytes.baseAddress.map { CMBlockBufferReplaceDataBytes(
                      with: $0, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) == noErr } ?? false
              }),
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count / channels,
                presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample
        else { throw CodedError(.conversionFailed) }
        return sample
    }

    /// Decodes a sound without writing it.
    static func read(
        _ asset: AVAsset, _ track: AVAssetTrack, rate: Double, channels: Int, seconds: Double,
        progress: @Sendable (Double) -> Void, _ body: ([Float]) throws -> Void
    ) throws {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw CodedError(.inputDamaged) }
        let output = soundOutput([track], rate: rate, channels: channels)
        guard reader.canAdd(output) else { throw CodedError(.conversionFailed) }
        reader.add(output)
        guard reader.startReading() else { throw CodedError(.inputDamaged) }
        defer { reader.cancelReading() }
        while try autoreleasepool(invoking: {
            try OwnThread.checkCancellation()
            guard let buffer = output.copyNextSampleBuffer() else { return false }
            try body(try samples(buffer))
            progress(CMSampleBufferGetPresentationTimeStamp(buffer).seconds / max(seconds, 0.001))
            return true
        }) {}
        guard reader.status == .completed else { throw CodedError(.inputDamaged) }
    }
}

/// Moves samples of one kind to the writer. Used by one task only.
final class Pump: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let seconds: Double
    private let progress: @Sendable (Double) -> Void
    private let next: () throws -> CMSampleBuffer?

    init(
        writer: AVAssetWriter, input: AVAssetWriterInput, seconds: Double, progress: @escaping @Sendable (Double) -> Void,
        next: @escaping () throws -> CMSampleBuffer?
    ) {
        (self.writer, self.input, self.seconds, self.progress, self.next) = (writer, input, seconds, progress, next)
    }

    /// The writer waits for both kinds, so they have to move forward together.
    static func run(_ pumps: [Pump]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for pump in pumps { group.addTask { @concurrent in try await OwnThread.run { try pump.work() } } }
            try await group.waitForAll()
        }
    }

    /// Waits, so it needs a thread of its own.
    private func work() throws {
        defer { input.markAsFinished() }
        while true {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw CodedError(.conversionFailed) }
                try OwnThread.checkCancellation()
                Thread.sleep(forTimeInterval: 0.002)
            }
            try OwnThread.checkCancellation()
            let isOver = try autoreleasepool {
                guard let sample = try next() else { return true }
                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard input.append(sample) else { throw CodedError(.conversionFailed) }
                progress(time / max(seconds, 0.001))
                return false
            }
            if isOver { return }
        }
    }
}
