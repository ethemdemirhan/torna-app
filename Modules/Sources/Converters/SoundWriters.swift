import AVFoundation
import Foundation
import Mp3Encoder
import Observability

/// Takes a sound in small steps. `finish` is called once, after the last one.
protocol SoundWriter: AnyObject {
    /// Every buffer has to be in this format.
    var format: AVAudioFormat { get }
    func write(_ buffer: AVAudioPCMBuffer) throws
    func finish() throws
}

/// Changes the sample rate and the number of channels on the way to a writer.
final class SoundPipe {
    private let writer: any SoundWriter
    private var converter: AVAudioConverter?

    init(_ writer: any SoundWriter) { self.writer = writer }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        guard buffer.format != writer.format || converter != nil else { return try writer.write(buffer) }
        if converter == nil {
            converter = AVAudioConverter(from: buffer.format, to: writer.format)
            converter?.downmix = true
            converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        }
        try pump(buffer)
    }

    func finish() throws {
        if converter != nil { try pump(nil) }
        try writer.finish()
    }

    /// Without a buffer the rest that the converter holds back is written.
    private func pump(_ buffer: AVAudioPCMBuffer?) throws {
        guard let converter else { throw CodedError(.conversionFailed) }
        let feed = Feed(buffer)
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: writer.format, frameCapacity: 32_768)
            else { throw CodedError(.conversionFailed) }
            let status = converter.convert(to: output, error: nil, withInputFrom: feed.next)
            guard status != .error else { throw CodedError(.conversionFailed) }
            if output.frameLength > 0 { try writer.write(output) }
            guard status == .haveData else { return }
        }
    }
}

/// Gives one buffer to a converter, which asks for its input. Used by one task only.
private final class Feed: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    private let isLast: Bool

    init(_ buffer: AVAudioPCMBuffer?) { (self.buffer, isLast) = (buffer, buffer == nil) }

    func next(_ count: AVAudioPacketCount, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        defer { buffer = nil }
        status.pointee = buffer != nil ? .haveData : isLast ? .endOfStream : .noDataNow
        return buffer
    }
}

/// Formats that macOS writes itself.
final class SystemSoundWriter: SoundWriter {
    /// macOS leaves the header of a FLAC file empty when the sound is not longer than one block of 4,608 frames.
    private static let shortestFLAC: AVAudioFrameCount = 4_609
    private var file: AVAudioFile?
    private var missing: AVAudioFrameCount
    let format: AVAudioFormat

    init(_ url: URL, codec: AudioFormatID, rate: Double, channels: Int, bits: Int, isBigEndian: Bool = false) throws {
        var settings: [String: Any] = [AVFormatIDKey: codec, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
        settings.merge(codec == kAudioFormatLinearPCM
            ? [AVLinearPCMBitDepthKey: bits, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: isBigEndian]
            : [AVEncoderBitDepthHintKey: bits]) { $1 }
        let file: AVAudioFile
        do { file = try AVAudioFile(forWriting: url, settings: settings) } catch { throw CodedError(.conversionFailed) }
        (self.file, format) = (file, file.processingFormat)
        missing = codec == kAudioFormatFLAC ? Self.shortestFLAC : 0
    }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        do { try file?.write(from: buffer) } catch { throw CodedError(.conversionFailed) }
        missing -= min(missing, buffer.frameLength)
    }

    /// Fills a very short sound with silence. The sizes in the header are written when the file is released.
    func finish() throws {
        if missing > 0 {
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: missing), let samples = silence.floatChannelData
            else { throw CodedError(.conversionFailed) }
            silence.frameLength = missing
            for channel in 0..<Int(format.channelCount) { samples[channel].update(repeating: 0, count: Int(missing)) }
            try write(silence)
        }
        file = nil
    }
}

/// The only place that calls LAME. It receives decoded samples, never a file.
final class MP3Writer: SoundWriter {
    private static let rates = [8_000.0, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
    let format: AVAudioFormat
    private let encoder: OpaquePointer
    private let output: FileHandle
    private let tagBytes: Int

    init(_ url: URL, rate: Double, channels: Int, tags: SoundTags, quality: Double = 0.8) throws {
        let rate = Self.rates.first { $0 >= rate } ?? 48_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)),
              let encoder = lame_init() else { throw CodedError(.conversionFailed) }
        (self.format, self.encoder) = (format, encoder)
        do {
            // Variable bit rate from 0 (best) to 9. The usual quality of 0.8 means 2, about 190 kbit/s for music in stereo.
            guard lame_set_in_samplerate(encoder, Int32(rate)) == 0, lame_set_out_samplerate(encoder, Int32(rate)) == 0,
                  lame_set_num_channels(encoder, Int32(channels)) == 0, lame_set_VBR(encoder, vbr_default) == 0,
                  lame_set_VBR_q(encoder, Int32(min(max((1 - quality) * 10, 0), 9).rounded())) == 0, lame_set_bWriteVbrTag(encoder, 1) == 0
            else { throw CodedError(.conversionFailed) }
            lame_set_write_id3tag_automatic(encoder, 0)
            id3tag_init(encoder)
            for (name, text) in [("TIT2", tags.title), ("TPE1", tags.artist), ("TALB", tags.album)] {
                guard let text else { continue }
                // Starts with a byte order mark and ends with a zero.
                guard id3tag_set_textinfo_utf16(encoder, name, [0xFEFF] + Array(text.utf16) + [0]) == 0
                else { throw CodedError(.conversionFailed) }
            }
            guard lame_init_params(encoder) >= 0 else { throw CodedError(.conversionFailed) }
            let size = tags.isEmpty ? 0 : lame_get_id3v2_tag(encoder, nil, 0)
            var tag = [UInt8](repeating: 0, count: size)
            guard size == 0 || lame_get_id3v2_tag(encoder, &tag, size) == size else { throw CodedError(.conversionFailed) }
            tagBytes = size
            output = try Self.create(url)
            try output.write(contentsOf: tag)
        } catch {
            lame_close(encoder)
            throw CodedError(.conversionFailed)
        }
    }

    deinit { lame_close(encoder) }

    static func create(_ url: URL) throws -> FileHandle {
        do {
            try Data().write(to: url, options: .withoutOverwriting)
            return try FileHandle(forWritingTo: url)
        } catch { throw CodedError(.conversionFailed) }
    }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        guard let samples = buffer.floatChannelData else { throw CodedError(.conversionFailed) }
        let count = Int(buffer.frameLength)
        // The size that the documentation of LAME asks for.
        var bytes = [UInt8](repeating: 0, count: count * 5 / 4 + 7_200)
        let right = buffer.format.channelCount > 1 ? samples[1] : samples[0]
        let size = lame_encode_buffer_ieee_float(encoder, samples[0], right, Int32(count), &bytes, Int32(bytes.count))
        try append(size, bytes)
    }

    func finish() throws {
        var bytes = [UInt8](repeating: 0, count: 7_200)
        let rest = lame_encode_flush(encoder, &bytes, Int32(bytes.count))
        try append(rest, bytes)
        // The first frame holds the exact length, which is known only now.
        var header = [UInt8](repeating: 0, count: 4_096)
        let size = lame_get_lametag_frame(encoder, &header, header.count)
        guard size <= header.count else { throw CodedError(.conversionFailed) }
        do {
            try output.seek(toOffset: UInt64(tagBytes))
            try output.write(contentsOf: header.prefix(size))
            try output.close()
        } catch { throw CodedError(.conversionFailed) }
    }

    private func append(_ size: Int32, _ bytes: [UInt8]) throws {
        guard size >= 0 else { throw CodedError(.conversionFailed) }
        do { try output.write(contentsOf: bytes.prefix(Int(size))) } catch { throw CodedError(.conversionFailed) }
    }
}

/// OPUS in an Ogg file. macOS encodes the packets, but cannot write the file around them (RFC 3533 and RFC 7845).
final class OpusWriter: SoundWriter {
    private static let rate = 48_000.0
    private static let framesPerPacket = 960
    /// One second.
    private static let packetsPerPage = 50

    let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let output: FileHandle
    private let serial = UInt32.random(in: 1 ... .max)
    private let skipped: Int
    private var page: UInt32 = 0
    private var packets: [Data] = []
    private var writtenPackets = 0
    private var frames = 0

    init(_ url: URL, rate: Double, channels: Int, tags: SoundTags, quality: Double = 0.8) throws {
        var opus = AudioStreamBasicDescription(
            mSampleRate: Self.rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)),
              let target = AVAudioFormat(streamDescription: &opus),
              let converter = AVAudioConverter(from: format, to: target) else { throw CodedError(.conversionFailed) }
        converter.bitRate = Int((32_000 + quality * 160_000) * (channels == 1 ? 0.6 : 1))
        (self.format, self.converter, skipped) = (format, converter, Int(converter.primeInfo.leadingFrames))
        output = try MP3Writer.create(url)

        var head = Data("OpusHead".utf8) + [1, UInt8(channels)]
        head += Self.number(skipped, 2) + Self.number(Int(rate), 4) + Self.number(0, 3)
        try writePage([head], position: 0, flags: 2)
        let texts = [("TITLE", tags.title), ("ARTIST", tags.artist), ("ALBUM", tags.album)].compactMap { name, text in
            text.map { Data("\(name)=\($0)".utf8) }
        }
        var comments = Data("OpusTags".utf8)
        let encoder = Data("AudioToolbox".utf8)
        comments += Self.number(encoder.count, 4) + encoder + Self.number(texts.count, 4)
        for text in texts { comments += Self.number(text.count, 4) + text }
        try writePage([comments], position: 0, flags: 0)
    }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        frames += Int(buffer.frameLength)
        try pump(buffer)
        // The last packets wait, because the last page needs a mark and the exact end.
        while packets.count > 2 * Self.packetsPerPage { try writeSound(Self.packetsPerPage, isLast: false) }
    }

    func finish() throws {
        try pump(nil)
        let end = skipped + Int((Double(frames) * Self.rate / format.sampleRate).rounded())
        let needed = (end + Self.framesPerPacket - 1) / Self.framesPerPacket - writtenPackets
        guard needed > 0, packets.count >= needed else { throw CodedError(.conversionFailed) }
        packets.removeLast(packets.count - needed)
        while packets.count > Self.packetsPerPage { try writeSound(Self.packetsPerPage, isLast: false) }
        try writeSound(packets.count, isLast: true, end: end)
        do { try output.close() } catch { throw CodedError(.conversionFailed) }
    }

    private func pump(_ buffer: AVAudioPCMBuffer?) throws {
        let feed = Feed(buffer)
        while true {
            let result = AVAudioCompressedBuffer(
                format: converter.outputFormat, packetCapacity: 32, maximumPacketSize: converter.maximumOutputPacketSize)
            let status = converter.convert(to: result, error: nil, withInputFrom: feed.next)
            guard status != .error else { throw CodedError(.conversionFailed) }
            if result.packetCount > 0 {
                guard let places = result.packetDescriptions else { throw CodedError(.conversionFailed) }
                for index in 0..<Int(result.packetCount) {
                    let (start, size) = (Int(places[index].mStartOffset), Int(places[index].mDataByteSize))
                    guard start >= 0, size > 0, start + size <= Int(result.byteLength) else { throw CodedError(.conversionFailed) }
                    packets.append(Data(bytes: result.data + start, count: size))
                }
            }
            guard status == .haveData else { return }
        }
    }

    private func writeSound(_ count: Int, isLast: Bool, end: Int = 0) throws {
        writtenPackets += count
        try writePage(
            Array(packets.prefix(count)), position: isLast ? end : writtenPackets * Self.framesPerPacket, flags: isLast ? 4 : 0)
        packets.removeFirst(count)
    }

    private func writePage(_ packets: [Data], position: Int, flags: UInt8) throws {
        var pending = packets[...]
        while !pending.isEmpty {
            // A page holds at most 255 segments of 255 bytes. A packet ends with the first shorter segment.
            var segments: [UInt8] = []
            var body = Data()
            while let packet = pending.first, segments.count + packet.count / 255 + 1 <= 255 {
                segments += [UInt8](repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]
                body += packet
                pending.removeFirst()
            }
            guard !segments.isEmpty else { throw CodedError(.conversionFailed) }
            let isLast = pending.isEmpty
            let missing = pending.count * Self.framesPerPacket
            var data = Data("OggS".utf8) + [0, isLast ? flags : 0]
            data += Self.number(isLast ? position : (writtenPackets * Self.framesPerPacket - missing), 8)
            data += Self.number(Int(serial), 4) + Self.number(Int(page), 4) + Self.number(0, 4)
            data += [UInt8(segments.count)] + segments + body
            data.replaceSubrange(22..<26, with: Self.number(Int(OggChecksum.value(data)), 4))
            page += 1
            do { try output.write(contentsOf: data) } catch { throw CodedError(.conversionFailed) }
        }
    }

    private static func number(_ value: Int, _ length: Int) -> Data {
        Data((0..<length).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }
}

enum OggChecksum {
    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index) << 24) { value, _ in value & 0x8000_0000 == 0 ? value << 1 : value << 1 ^ 0x04C1_1DB7 }
    }

    static func value(_ data: Data) -> UInt32 { data.reduce(0) { $0 << 8 ^ table[Int($0 >> 24) ^ Int($1)] } }
}
