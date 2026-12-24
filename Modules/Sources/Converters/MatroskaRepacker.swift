import AVFoundation
import FileSecurity
import Foundation
import Observability
import VideoToolbox

/// Puts the frames of a Matroska file into a QuickTime file, as they are. From there on macOS understands them.
enum MatroskaRepacker {
    /// Picture formats that every player of MOV and MP4 knows.
    static let common: Set<FourCharCode> = [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha]

    static func repack(
        _ file: MatroskaFile, to url: URL, picture: Bool = true, sound: Bool = true, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let tracks = [picture ? file.video : nil, sound ? file.audio : nil].compactMap { $0 }
        guard !tracks.isEmpty else { throw CodedError(.inputDamaged) }
        guard !tracks.contains(where: \.isProtected) else { throw CodedError(.inputProtected) }
        guard !tracks.contains(where: \.isPacked) else { throw CodedError(.inputCodecUnsupported) }
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mov) } catch { throw CodedError(.conversionFailed) }
        var pumps: [Pump] = []
        for track in tracks {
            let isVideo = track.kind == .video
            let format = try isVideo ? pictureFormat(track, file) : soundFormat(track, file)
            let input = AVAssetWriterInput(mediaType: isVideo ? .video : .audio, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            // The usual clock of movies. It also holds whole milliseconds, the clock of Matroska.
            if isVideo { input.mediaTimeScale = 90_000 }
            guard writer.canAdd(input) else { throw CodedError(.inputCodecUnsupported) }
            writer.add(input)
            let isLeading = isVideo || tracks.count == 1
            let silent: @Sendable (Double) -> Void = { _ in }
            let next = try isVideo ? pictures(track, file, format) : sounds(track, file, format)
            pumps.append(Pump(writer: writer, input: input, seconds: file.seconds, progress: isLeading ? progress : silent, next: next))
        }
        guard writer.startWriting() else { throw CodedError(.conversionFailed) }
        writer.startSession(atSourceTime: .zero)
        do { try await Pump.run(pumps) } catch {
            writer.cancelWriting()
            throw error
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw CodedError(.conversionFailed) }
    }

    // MARK: Formats

    private static func pictureFormat(_ track: MatroskaFile.Track, _ file: MatroskaFile) throws -> CMFormatDescription {
        let first = track.frames.first(where: \.isKey).map { file.content($0, track) } ?? Data()
        let codec: CMVideoCodecType
        let atom: (String, Data)
        switch track.codec {
        case "V_MPEG4/ISO/AVC": (codec, atom) = (kCMVideoCodecType_H264, ("avcC", track.configuration.isEmpty ? try StartCodes.configuration(first) : track.configuration))
        case "V_MPEGH/ISO/HEVC": (codec, atom) = (kCMVideoCodecType_HEVC, ("hvcC", track.configuration))
        case "V_VP9": (codec, atom) = (kCMVideoCodecType_VP9, ("vpcC", try VP9.configuration(first, track)))
        case "V_AV1": (codec, atom) = (kCMVideoCodecType_AV1, ("av1C", track.configuration))
        default: throw CodedError(.inputCodecUnsupported)
        }
        guard !atom.1.isEmpty else { throw CodedError(.inputDamaged) }
        if codec == kCMVideoCodecType_VP9 { VTRegisterSupplementalVideoDecoderIfAvailable(codec) }
        var extensions: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom.0: atom.1]]
        if track.colors.primaries != 2, let name = CVColorPrimariesGetStringForIntegerCodePoint(Int32(track.colors.primaries)) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = name.takeUnretainedValue()
        }
        if track.colors.transfer != 2, let name = CVTransferFunctionGetStringForIntegerCodePoint(Int32(track.colors.transfer)) {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = name.takeUnretainedValue()
        }
        if track.colors.matrix != 2, let name = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(track.colors.matrix)) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = name.takeUnretainedValue()
        }
        // Pixels that are not square.
        let (wide, high) = (track.displayWidth * track.height, track.displayHeight * track.width)
        if wide > 0, high > 0, wide != high, wide < 1 << 31, high < 1 << 31, (0.1...10).contains(Double(wide) / Double(high)) {
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: wide, kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: high]
        }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: codec, width: Int32(track.width), height: Int32(track.height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        guard let format else { throw CodedError(.inputDamaged) }
        return format
    }

    private static func soundFormat(_ track: MatroskaFile.Track, _ file: MatroskaFile) throws -> CMFormatDescription {
        let first = track.frames.first.map { file.content($0, track) } ?? Data()
        var description = AudioStreamBasicDescription()
        description.mSampleRate = track.rate
        description.mChannelsPerFrame = UInt32(track.channels)
        var cookie = Data()
        switch track.codec {
        case "A_AAC":
            cookie = try AACCookie.wrap(track.configuration)
            description = try AACCookie.format(cookie)
        case "A_OPUS":
            guard track.configuration.starts(with: Data("OpusHead".utf8)) else { throw CodedError(.inputDamaged) }
            description.mFormatID = kAudioFormatOpus
            description.mSampleRate = 48_000
            description.mFramesPerPacket = UInt32(try OpusPacket.samples(first))
            cookie = track.configuration
        case "A_MPEG/L3":
            description.mFormatID = kAudioFormatMPEGLayer3
            description.mFramesPerPacket = track.rate < 32_000 ? 576 : 1_152
        case "A_AC3": (description.mFormatID, description.mFramesPerPacket) = (kAudioFormatAC3, 1_536)
        case "A_EAC3": (description.mFormatID, description.mFramesPerPacket) = (kAudioFormatEnhancedAC3, 1_536)
        case "A_PCM/INT/LIT", "A_PCM/INT/BIG":
            guard [16, 24, 32].contains(track.bits) else { throw CodedError(.inputCodecUnsupported) }
            description.mFormatID = kAudioFormatLinearPCM
            description.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
                | (track.codec.hasSuffix("BIG") ? kAudioFormatFlagIsBigEndian : 0)
            description.mBitsPerChannel = UInt32(track.bits)
            description.mBytesPerFrame = UInt32(track.channels * track.bits / 8)
            (description.mBytesPerPacket, description.mFramesPerPacket) = (description.mBytesPerFrame, 1)
        default: throw CodedError(.inputCodecUnsupported)
        }
        var format: CMAudioFormatDescription?
        cookie.withUnsafeBytes { bytes in
            _ = CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: bytes.count,
                magicCookie: bytes.baseAddress, extensions: nil, formatDescriptionOut: &format)
        }
        guard let format else { throw CodedError(.inputDamaged) }
        return format
    }

    // MARK: Samples

    /// Matroska names only when a frame is shown. QuickTime also wants to know when it is decoded.
    static func decodeTimes(_ times: [Int]) -> [Int] {
        let sorted = times.sorted()
        // Frames are decoded in their order in the file, and none of them may be shown before that.
        let delay = zip(sorted, times).reduce(0) { max($0, $1.0 - $1.1) }
        return sorted.map { $0 - delay }
    }

    private static func pictures(_ track: MatroskaFile.Track, _ file: MatroskaFile, _ format: CMFormatDescription) -> () throws -> CMSampleBuffer? {
        // Nothing can be shown before the first complete picture.
        let frames = track.frames.drop { !$0.isKey }
        let times = frames.map(\.time)
        let decodeTimes = decodeTimes(times)
        let hasStartCodes = track.codec == "V_MPEG4/ISO/AVC" && track.configuration.isEmpty
        var index = 0
        return {
            guard index < times.count else { return nil }
            defer { index += 1 }
            let frame = frames[frames.startIndex + index]
            var timing = CMSampleTimingInfo(
                duration: .invalid, presentationTimeStamp: CMTime(value: Int64(times[index]), timescale: 1_000_000_000),
                decodeTimeStamp: CMTime(value: Int64(decodeTimes[index]), timescale: 1_000_000_000))
            let content = hasStartCodes ? StartCodes.replaced(file.content(frame, track)) : file.content(frame, track)
            guard !content.isEmpty else { throw CodedError(.inputDamaged) }
            let block = try block(content)
            var size = content.count
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
            else { throw CodedError(.conversionFailed) }
            if !frame.isKey, let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
                list.first?[kCMSampleAttachmentKey_NotSync] = true
            }
            return sample
        }
    }

    private static func sounds(_ track: MatroskaFile.Track, _ file: MatroskaFile, _ format: CMFormatDescription) throws -> () throws -> CMSampleBuffer? {
        guard let description = format.audioStreamBasicDescription, description.mSampleRate > 0 else { throw CodedError(.inputDamaged) }
        let rate = description.mSampleRate
        let isPCM = description.mFormatID == kAudioFormatLinearPCM
        var index = 0
        // Whole milliseconds are too coarse for sound. Samples are counted instead, as long as both agree.
        var position: Double?
        return {
            guard index < track.frames.count else { return nil }
            var content = Data()
            var packets: [AudioStreamPacketDescription] = []
            var samples = 0
            let stated = Double(track.frames[index].time - track.delay) / 1e9
            let start = position.flatMap { abs($0 - stated) < 0.06 ? $0 : nil } ?? stated
            while index < track.frames.count, packets.count < 64, content.count < 1 << 20 {
                let frame = track.frames[index]
                let expected = start + Double(samples) / rate
                guard packets.isEmpty || abs(expected - Double(frame.time - track.delay) / 1e9) < 0.06 else { break }
                let data = file.content(frame, track)
                index += 1
                guard !data.isEmpty else { continue }
                packets.append(AudioStreamPacketDescription(
                    mStartOffset: Int64(content.count), mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count)))
                content += data
                samples += isPCM ? data.count / Int(max(description.mBytesPerFrame, 1)) : Int(description.mFramesPerPacket)
                if description.mFormatID == kAudioFormatOpus, try OpusPacket.samples(data) != Int(description.mFramesPerPacket) {
                    throw CodedError(.inputCodecUnsupported)
                }
            }
            guard !packets.isEmpty else { return nil }
            position = start + Double(samples) / rate
            if isPCM { content = content.prefix(samples * Int(description.mBytesPerFrame)) }
            guard !content.isEmpty else { throw CodedError(.inputDamaged) }
            var sample: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: try block(content), formatDescription: format, sampleCount: isPCM ? samples : packets.count,
                presentationTimeStamp: CMTime(seconds: start, preferredTimescale: CMTimeScale(rate)),
                packetDescriptions: isPCM ? nil : packets, sampleBufferOut: &sample) == noErr, let sample
            else { throw CodedError(.conversionFailed) }
            // Sound before the start is the extra beginning of an encoder. macOS 26 plays it unless it is marked for removal.
            if start < 0, !isPCM {
                let extra = CMTime(seconds: min(-start, Double(samples) / rate), preferredTimescale: CMTimeScale(rate))
                CMSetAttachment(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                                value: CMTimeCopyAsDictionary(extra, allocator: nil), attachmentMode: kCMAttachmentMode_ShouldPropagate)
            }
            return sample
        }
    }

    private static func block(_ content: Data) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: content.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: content.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
            content.withUnsafeBytes({ bytes in
                bytes.baseAddress.map {
                    CMBlockBufferReplaceDataBytes(with: $0, blockBuffer: block, offsetIntoDestination: 0, dataLength: content.count) == noErr
                } ?? false
            }) else { throw CodedError(.conversionFailed) }
        return block
    }
}

/// Some recorders write H.264 as if it was sent over the air: parts are divided by marks instead of naming their length.
enum StartCodes {
    static func parts(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var marks: [(start: Int, end: Int)] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index + 2] > 1 { index += 3; continue }
            guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else { index += 1; continue }
            marks.append((index > 0 && bytes[index - 1] == 0 ? index - 1 : index, index + 3))
            index += 3
        }
        return marks.indices.compactMap { place in
            let end = place + 1 < marks.count ? marks[place + 1].start : bytes.count
            return marks[place].end < end ? Data(bytes[marks[place].end..<end]) : nil
        }
    }

    static func replaced(_ data: Data) -> Data {
        parts(data).reduce(into: Data()) { result, part in
            result += withUnsafeBytes(of: UInt32(part.count).bigEndian) { Data($0) } + part
        }
    }

    /// The decoder settings stand at the beginning of the first complete picture.
    static func configuration(_ frame: Data) throws -> Data {
        let parts = parts(frame)
        guard let sequence = parts.first(where: { $0[0] & 0x1F == 7 }), let picture = parts.first(where: { $0[0] & 0x1F == 8 }),
              sequence.count >= 4, sequence.count < 1 << 16, picture.count < 1 << 16 else { throw CodedError(.inputDamaged) }
        func part(_ data: Data) -> Data { Data([UInt8(data.count >> 8), UInt8(data.count & 0xFF)]) + data }
        // Version, profile, compatibility and level, then lengths of four bytes and one set of each kind.
        return Data([1, sequence[1], sequence[2], sequence[3], 0xFF, 0xE1]) + part(sequence) + Data([1]) + part(picture)
    }
}

enum OpusPacket {
    /// At 48 kHz. The first byte names the length and number of frames.
    static func samples(_ packet: Data) throws -> Int {
        let bytes = [UInt8](packet.prefix(2))
        guard let first = bytes.first else { throw CodedError(.inputDamaged) }
        let kind = Int(first >> 3)
        let frame = kind < 12 ? [480, 960, 1_920, 2_880][kind % 4] : kind < 16 ? [480, 960][kind % 2] : [120, 240, 480, 960][kind % 4]
        let count = switch first & 3 {
        case 0: 1
        case 1, 2: 2
        default: bytes.count > 1 ? Int(bytes[1] & 0x3F) : 0
        }
        guard (1...48).contains(count), frame * count <= 5_760 else { throw CodedError(.inputDamaged) }
        return frame * count
    }
}

/// QuickTime keeps the settings of AAC in nested descriptions, Matroska keeps only the innermost one.
enum AACCookie {
    static func wrap(_ settings: Data) throws -> Data {
        guard (2...100).contains(settings.count) else { throw CodedError(.inputDamaged) }
        func part(_ tag: UInt8, _ content: Data) -> Data { Data([tag, UInt8(content.count)]) + content }
        let decoder = Data([0x40, 0x15]) + Data(count: 11) + part(5, settings)
        return part(3, Data([0, 0, 0]) + part(4, decoder) + part(6, Data([2])))
    }

    static func unwrap(_ cookie: Data) throws -> Data {
        let bytes = [UInt8](cookie)
        var position = 0
        while position < bytes.count {
            let tag = bytes[position]
            position += 1
            var length = 0
            for _ in 0..<4 {
                guard position < bytes.count else { throw CodedError(.conversionFailed) }
                let byte = bytes[position]
                position += 1
                length = length << 7 | Int(byte & 0x7F)
                if byte & 0x80 == 0 { break }
            }
            guard length <= bytes.count - position else { throw CodedError(.conversionFailed) }
            switch tag {
            case 3: position += 3
            case 4: position += 13
            case 5: return Data(bytes[position..<position + length])
            default: position += length
            }
        }
        throw CodedError(.conversionFailed)
    }

    /// Lets the system find out rate and channels, because old and new kinds of AAC name them differently.
    static func format(_ cookie: Data) throws -> AudioStreamBasicDescription {
        var description = AudioStreamBasicDescription()
        description.mFormatID = kAudioFormatMPEG4AAC
        let status = cookie.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return OSStatus(-50) }
            var information = AudioFormatInfo(mASBD: description, mMagicCookie: start, mMagicCookieSize: UInt32(bytes.count))
            var list = [AudioFormatListItem](repeating: AudioFormatListItem(), count: 8)
            var size = UInt32(list.count * MemoryLayout<AudioFormatListItem>.stride)
            let status = AudioFormatGetProperty(
                kAudioFormatProperty_FormatList, UInt32(MemoryLayout<AudioFormatInfo>.size), &information, &size, &list)
            if status == noErr, size > 0 { description = list[0].mASBD }
            return status
        }
        guard status == noErr, description.mSampleRate > 0, description.mChannelsPerFrame > 0, description.mFramesPerPacket > 0
        else { throw CodedError(.inputDamaged) }
        return description
    }
}

enum VP9 {
    /// The settings that MP4 wants stand at the beginning of the first frame.
    static func configuration(_ frame: Data, _ track: MatroskaFile.Track) throws -> Data {
        var bits = frame.prefix(8).flatMap { byte in (0..<8).map { byte >> (7 - $0) & 1 } }[...]
        func read(_ count: Int) throws -> UInt8 {
            guard bits.count >= count else { throw CodedError(.inputDamaged) }
            defer { bits = bits.dropFirst(count) }
            return bits.prefix(count).reduce(0) { $0 << 1 | $1 }
        }
        guard try read(2) == 2 else { throw CodedError(.inputDamaged) }
        let low = try read(1), high = try read(1)
        let profile = high << 1 | low
        if profile == 3 { _ = try read(1) }
        // Shows an older frame again, is no key frame, or has no sync code.
        guard try read(1) == 0, try read(1) == 0 else { throw CodedError(.inputDamaged) }
        _ = try read(2)
        guard try read(8) == 0x49, try read(8) == 0x83, try read(8) == 0x42 else { throw CodedError(.inputDamaged) }
        let depth: UInt8 = profile >= 2 ? (try read(1) == 1 ? 12 : 10) : 8
        let space = try read(3)
        var chroma: UInt8 = 1
        var isFull = false
        if space == 7 { (chroma, isFull) = (3, true) } else {
            isFull = try read(1) == 1
            if profile & 1 == 1 {
                let (x, y) = (try read(1), try read(1))
                chroma = x == 1 ? 2 : y == 1 ? 1 : 3
            }
        }
        // Level 0 means unknown. The decoder looks at the size of the picture anyway.
        return Data([1, 0, 0, 0, profile, 0, depth << 4 | chroma << 1 | (isFull ? 1 : 0),
                     UInt8(track.colors.primaries), UInt8(track.colors.transfer), UInt8(track.colors.matrix), 0, 0])
    }
}
