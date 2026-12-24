import AVFoundation
import FileSecurity
import Foundation
import Observability

/// Copies picture and sound of a movie into an MKV file without changing them.
final class MatroskaWriter {
    private struct Packet {
        let track: Int
        /// Nanoseconds.
        let time: Int
        let isKey: Bool
        let content: Data
    }

    private struct Source {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let entry: Data
        let isVideo: Bool
        var delay = 0
        var waiting: [Packet] = []
        var isOver = false
    }

    private static let clusterNanoseconds = 5_000_000_000
    private let handle: FileHandle
    private var sources: [Source] = []
    /// Where the content of the file begins. All positions inside count from here.
    private var start = 0
    private var position = 0
    private var cluster = Data()
    private var clusterTime = 0
    private var cues = Data()
    private var last = 0

    /// Returns false when the movie has to be encoded again first.
    static func write(_ info: MediaInfo, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Bool {
        guard info.transform.isIdentity else { return false }
        for (track, range) in [(info.videoTrack, info.videoRange), (info.audioTrack, info.audioRange)] {
            guard let track else { continue }
            // A movie that was cut keeps its unseen parts. They must not come back.
            let segments: [AVAssetTrackSegment]
            do { segments = try await track.load(.segments) } catch { throw CodedError(.inputDamaged) }
            guard segments.count(where: { !$0.isEmpty }) <= 1, range.start.seconds < 0.5 || track.mediaType == .audio else { return false }
        }
        var formats: [(track: AVAssetTrack, format: CMFormatDescription)] = []
        do {
            for track in [info.videoTrack, info.audioTrack].compactMap({ $0 }) {
                let list = try await track.load(.formatDescriptions)
                guard list.count == 1 else { return false }
                formats.append((track, list[0]))
            }
        } catch { throw CodedError(.inputDamaged) }
        var parts: [(AVAssetTrack, Data)] = []
        for (index, part) in formats.enumerated() {
            guard let entry = try entry(part.format, info, number: index + 1) else { return false }
            parts.append((part.track, entry))
        }
        let writer = try MatroskaWriter(url, info.asset, parts)
        nonisolated(unsafe) let own = writer
        let seconds = info.seconds
        let isDone = try await OwnThread.run { try own.run(seconds, progress) }
        if !isDone { do { try FileManager.default.removeItem(at: url) } catch { throw CodedError(.tempFolderFailed) } }
        return isDone
    }

    private init(_ url: URL, _ asset: AVAsset, _ parts: [(track: AVAssetTrack, entry: Data)]) throws {
        handle = try MP3Writer.create(url)
        for part in parts {
            let reader: AVAssetReader
            do { reader = try AVAssetReader(asset: asset) } catch { throw CodedError(.inputDamaged) }
            let output = AVAssetReaderTrackOutput(track: part.track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CodedError(.conversionFailed) }
            reader.add(output)
            guard reader.startReading() else { throw CodedError(.inputDamaged) }
            sources.append(Source(reader: reader, output: output, entry: part.entry, isVideo: part.track.mediaType == .video))
        }
    }

    // MARK: Tracks

    /// The description of a track, or nil when MKV players do not know its format.
    private static func entry(_ format: CMFormatDescription, _ info: MediaInfo, number: Int) throws -> Data? {
        var content = unsigned(0xD7, number) + unsigned(0x73C5, number) + unsigned(0x9C, 0) + text(0x22B59C, "und")
        if format.mediaType == .video {
            let codec: (name: String, atom: String)
            switch format.mediaSubType {
            case .h264: codec = ("V_MPEG4/ISO/AVC", "avcC")
            case .hevc: codec = ("V_MPEGH/ISO/HEVC", "hvcC")
            default: return nil
            }
            let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
            guard let settings = atoms?[codec.atom] as? Data else { return nil }
            let size = CMVideoFormatDescriptionGetDimensions(format)
            let shown = CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: true, useCleanAperture: false)
            var picture = unsigned(0xB0, Int(size.width)) + unsigned(0xBA, Int(size.height))
            if abs(shown.width - Double(size.width)) >= 1 || abs(shown.height - Double(size.height)) >= 1 {
                picture += unsigned(0x54B0, Int(shown.width.rounded())) + unsigned(0x54BA, Int(shown.height.rounded()))
            }
            var colors = Data()
            func color(_ id: UInt32, _ key: CFString, _ number: (CFString?) -> Int32) {
                guard let name = CMFormatDescriptionGetExtension(format, extensionKey: key) as? String else { return }
                colors += unsigned(id, Int(number(name as CFString)))
            }
            color(0x55B1, kCMFormatDescriptionExtension_YCbCrMatrix, CVYCbCrMatrixGetIntegerCodePointForString)
            color(0x55BA, kCMFormatDescriptionExtension_TransferFunction, CVTransferFunctionGetIntegerCodePointForString)
            color(0x55BB, kCMFormatDescriptionExtension_ColorPrimaries, CVColorPrimariesGetIntegerCodePointForString)
            if !colors.isEmpty { picture += element(0x55B0, colors) }
            content += unsigned(0x83, 1) + text(0x86, codec.name) + element(0x63A2, settings)
                + unsigned(0x23E383, Int(1e9 / max(info.framesPerSecond, 0.1))) + element(0xE0, picture)
            return content
        }
        guard let description = format.audioStreamBasicDescription else { return nil }
        var length = 0
        let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &length).map { Data(bytes: $0, count: length) } ?? Data()
        var name = ""
        var settings = Data()
        switch description.mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: (name, settings) = ("A_AAC", try AACCookie.unwrap(cookie))
        case kAudioFormatMPEGLayer3: name = "A_MPEG/L3"
        case kAudioFormatAC3: name = "A_AC3"
        case kAudioFormatEnhancedAC3: name = "A_EAC3"
        case kAudioFormatLinearPCM:
            let flags = description.mFormatFlags
            guard flags & kAudioFormatFlagIsFloat == 0, flags & kAudioFormatFlagIsSignedInteger != 0, flags & kAudioFormatFlagIsPacked != 0,
                  [16, 24, 32].contains(description.mBitsPerChannel) else { return nil }
            name = flags & kAudioFormatFlagIsBigEndian == 0 ? "A_PCM/INT/LIT" : "A_PCM/INT/BIG"
        default: return nil
        }
        content += unsigned(0x83, 2) + text(0x86, name)
        if !settings.isEmpty { content += element(0x63A2, settings) }
        var sound = decimal(0xB5, description.mSampleRate) + unsigned(0x9F, Int(description.mChannelsPerFrame))
        if name.hasPrefix("A_PCM") { sound += unsigned(0x6264, Int(description.mBitsPerChannel)) }
        return content + element(0xE1, sound)
    }

    // MARK: Writing

    private func run(_ seconds: Double, _ progress: (Double) -> Void) throws -> Bool {
        defer {
            for source in sources { source.reader.cancelReading() }
            // Everything was written already, or the file is thrown away.
            do { try handle.close() } catch { last = 0 }
        }
        for index in sources.indices { try fill(index) }
        guard sources.contains(where: { !$0.waiting.isEmpty }) else { throw CodedError(.inputDamaged) }
        for index in sources.indices {
            let first = sources[index].waiting.map(\.time).min() ?? 0
            if sources[index].isVideo { guard first > -1_000_000 else { return false } } else { sources[index].delay = max(0, -first) }
        }
        // MKV has no sound before its start. The extra beginning of the encoder is named instead, and players skip it.
        guard sources.allSatisfy({ $0.delay < 1_000_000_000 }) else { return false }

        let header = unsigned(0x4286, 1) + unsigned(0x42F7, 1) + unsigned(0x42F2, 4) + unsigned(0x42F3, 8) + Self.text(0x4282, "matroska")
            + unsigned(0x4287, 4) + unsigned(0x4285, 2)
        try write(Self.element(Matroska.header, header))
        // The length follows at the end.
        try write(Self.name(Matroska.segment) + Self.wide(0))
        start = position
        let front = frontPart(infoAt: 0, tracksAt: 0, cuesAt: 0, duration: 0)
        try write(front.data)
        let tracksAt = position - start
        try write(Self.element(Matroska.tracks, sources.reduce(into: Data()) { result, source in
            result += Self.element(0xAE, source.entry + (source.delay > 0 ? unsigned(0x56AA, source.delay) : Data()))
        }))

        while let index = next() {
            try OwnThread.checkCancellation()
            let packet = sources[index].waiting.removeFirst()
            try add(packet, delay: sources[index].delay)
            progress(Double(packet.time) / 1e9 / max(seconds, 0.001))
            if sources[index].waiting.isEmpty { try autoreleasepool { try fill(index) } }
        }
        for source in sources { guard source.reader.status == .completed else { throw CodedError(.inputDamaged) } }
        try closeCluster()
        let cuesAt = position - start
        try write(Self.element(Matroska.cues, cues))
        let length = position - start
        try write(Self.wide(length), at: start - 8)
        try write(frontPart(infoAt: front.infoAt, tracksAt: tracksAt, cuesAt: cuesAt, duration: max(seconds, Double(last) / 1e9)).data, at: start)
        return true
    }

    /// The source whose next packet comes first.
    private func next() -> Int? {
        sources.indices.filter { !sources[$0].waiting.isEmpty }.min { sources[$0].waiting[0].time < sources[$1].waiting[0].time }
    }

    private func fill(_ index: Int) throws {
        while sources[index].waiting.isEmpty, !sources[index].isOver {
            guard let buffer = sources[index].output.copyNextSampleBuffer() else {
                sources[index].isOver = true
                guard sources[index].reader.status == .completed else { throw CodedError(.inputDamaged) }
                return
            }
            sources[index].waiting = try packets(buffer, index)
        }
    }

    private func packets(_ buffer: CMSampleBuffer, _ index: Int) throws -> [Packet] {
        let count = CMSampleBufferGetNumSamples(buffer)
        guard count > 0, let block = CMSampleBufferGetDataBuffer(buffer) else { return [] }
        // Up to macOS 26 the extra beginning of an encoder is marked for removal, and the time names what is left after it.
        // The packets are kept whole, so their time starts before that part. Later versions name that time themselves.
        let extra = CMGetAttachment(buffer, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil)
            .map { CMTimeMakeFromDictionary(($0 as? NSDictionary) as CFDictionary?) } ?? .zero
        let start = CMSampleBufferGetOutputPresentationTimeStamp(buffer) - (extra.isNumeric ? extra : .zero)
        guard start.isNumeric else { throw CodedError(.inputDamaged) }
        let length = CMBlockBufferGetDataLength(block)
        var content = Data(count: length)
        let isCopied = content.withUnsafeMutableBytes { bytes in
            bytes.baseAddress.map { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0) == noErr } ?? false
        }
        guard isCopied else { throw CodedError(.inputDamaged) }
        let time = Int((start.seconds * 1e9).rounded())
        let isPCM = CMSampleBufferGetFormatDescription(buffer)?.audioStreamBasicDescription?.mFormatID == kAudioFormatLinearPCM
        guard count > 1, !isPCM else {
            let list = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
            let isKey = !sources[index].isVideo || list?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
            return [Packet(track: index + 1, time: time, isKey: isKey, content: content)]
        }
        let duration = CMSampleBufferGetDuration(buffer).seconds / Double(count)
        guard !sources[index].isVideo, duration.isFinite, duration > 0 else { throw CodedError(.conversionFailed) }
        var result: [Packet] = []
        var offset = 0
        for sample in 0..<count {
            let size = CMSampleBufferGetSampleSize(buffer, at: sample)
            guard size > 0, size <= length - offset else { throw CodedError(.inputDamaged) }
            result.append(Packet(
                track: index + 1, time: time + Int(Double(sample) * duration * 1e9), isKey: true, content: Data(content[offset..<offset + size])))
            offset += size
        }
        return result
    }

    private func add(_ packet: Packet, delay: Int) throws {
        let time = max(0, packet.time + delay)
        last = max(last, time)
        let isPicture = sources[packet.track - 1].isVideo
        let startsAnew = isPicture ? packet.isKey : !sources.contains(where: \.isVideo) && time - clusterTime > Self.clusterNanoseconds
        if !cluster.isEmpty, startsAnew || abs(time - clusterTime) > Self.clusterNanoseconds || cluster.count > 4 << 20 { try closeCluster() }
        if cluster.isEmpty {
            clusterTime = time / 1_000_000 * 1_000_000
            cluster = unsigned(Matroska.time, time / 1_000_000)
            let place = unsigned(0xF7, packet.track) + unsigned(0xF1, position - start)
            if packet.isKey { cues += Self.element(0xBB, unsigned(0xB3, time / 1_000_000) + Self.element(0xB7, place)) }
        }
        let relative = Int((Double(time - clusterTime) / 1e6).rounded())
        guard let short = Int16(exactly: relative) else { throw CodedError(.conversionFailed) }
        let bits = UInt16(bitPattern: short)
        cluster += Self.element(Matroska.simpleBlock, Data([
            0x80 | UInt8(packet.track), UInt8(bits >> 8), UInt8(bits & 0xFF), packet.isKey ? 0x80 : 0]) + packet.content)
    }

    private func closeCluster() throws {
        guard !cluster.isEmpty else { return }
        try write(Self.element(Matroska.cluster, cluster))
        cluster = Data()
    }

    /// Always of the same length, because it is written twice.
    private func frontPart(infoAt: Int, tracksAt: Int, cuesAt: Int, duration: Double) -> (data: Data, infoAt: Int) {
        let seek = Self.element(Matroska.seekHead, [(Matroska.info, infoAt), (Matroska.tracks, tracksAt), (Matroska.cues, cuesAt)].reduce(into: Data()) {
            $0 += Self.element(0x4DBB, Self.element(0x53AB, Self.name($1.0)) + Self.element(0x53AC, Self.bytes($1.1, 8)))
        })
        let info = Self.element(Matroska.info, unsigned(0x2AD7B1, 1_000_000) + Self.decimal(0x4489, duration * 1_000)
            + Self.text(0x4D80, "Converter") + Self.text(0x5741, "Converter"))
        return (seek + info, seek.count)
    }

    private func write(_ data: Data, at place: Int? = nil) throws {
        do {
            if let place { try handle.seek(toOffset: UInt64(place)) }
            try handle.write(contentsOf: data)
        } catch { throw CodedError(.conversionFailed) }
        if place == nil { position += data.count }
    }

    // MARK: Elements

    private func unsigned(_ id: UInt32, _ value: Int) -> Data { Self.unsigned(id, value) }

    private static func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    private static func shortest(_ value: Int) -> Int { max(1, (71 - max(value, 0).leadingZeroBitCount) / 8) }
    static func name(_ id: UInt32) -> Data { bytes(Int(id), shortest(Int(id))) }
    private static func wide(_ size: Int) -> Data { Data([1]) + bytes(size, 7) }

    static func element(_ id: UInt32, _ content: Data) -> Data {
        var length = 1
        // All bits set means "unknown", so that number needs one byte more.
        while length < 8, content.count >= 1 << (7 * length) - 1 { length += 1 }
        return name(id) + bytes(content.count | 1 << (7 * length), length) + content
    }

    static func unsigned(_ id: UInt32, _ value: Int) -> Data { element(id, bytes(value, shortest(value))) }
    static func text(_ id: UInt32, _ value: String) -> Data { element(id, Data(value.utf8)) }
    static func decimal(_ id: UInt32, _ value: Double) -> Data { element(id, bytes(Int(bitPattern: UInt(value.bitPattern)), 8)) }
}
