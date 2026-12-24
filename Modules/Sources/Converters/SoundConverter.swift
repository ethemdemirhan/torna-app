import AVFoundation
import FileSecurity
import Foundation
import Observability

/// Every pair in which MP3, FLAC, OGG or OPUS takes part. `MediaConverter` does the others.
public struct SoundConverter: Converter {
    private static let maximumPCMBytes = 4_000_000_000.0
    public var component: LogComponent { .media }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        !MatroskaConverter.inputs.contains(input) && FormatCatalog.outputs(for: input).contains(output) && !SoundFile.formats.isDisjoint(with: [input, output])
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let source = try await Source(job.input, job.inputFormat, job.limits)
        let isDirect = job.output != .m4a
        // The system writes M4A files with their texts only from another file.
        let target = isDirect ? job.outputURL() : job.folder.appending(path: "decoded.caf")
        let channels = min(source.channels, 2)
        try await OwnThread.run {
            let writer = try Self.writer(target, job, source, channels: channels)
            try source.read(channels: channels, progress: { job.progress($0 * (isDirect ? 1 : 0.6)) }, into: SoundPipe(writer))
        }
        if !isDirect {
            let isDone = try await MediaConverter.export(
                MediaConverter.asset(target), preset: AVAssetExportPresetAppleM4A, to: .m4a, at: job.outputURL(),
                metadata: Self.items(source.tags), progress: { job.progress(0.6 + $0 * 0.4) })
            do { try FileManager.default.removeItem(at: target) } catch { throw CodedError(.tempFolderFailed) }
            guard isDone else { throw CodedError(.conversionFailed) }
        }
        var notices: [ConversionNotice] = []
        if source.channels > 2 { notices.append(.soundReduced) }
        let keepsTags = [.mp3, .ogg, .opus, .m4a].contains(job.output)
        if source.tags.hasMore || !keepsTags && !source.tags.isEmpty { notices.append(.metadataDropped) }
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        let source = try await Source(job.input, job.inputFormat, job.limits)
        var limits = job.limits
        limits.mediaSeconds *= 1.01
        let result = try await Source(output, job.output, limits, failure: .outputInvalid)
        guard result.channels == min(source.channels, 2), abs(result.seconds - source.seconds) <= max(0.5, source.seconds * 0.01)
        else { throw CodedError(.outputInvalid) }
    }

    private static func writer(_ url: URL, _ job: ConversionJob, _ source: Source, channels: Int) throws -> any SoundWriter {
        func builtIn(_ codec: AudioFormatID, bits: Int, isBigEndian: Bool = false) throws -> any SoundWriter {
            try SystemSoundWriter(url, codec: codec, rate: source.rate, channels: channels, bits: bits, isBigEndian: isBigEndian)
        }
        switch job.output {
        case .mp3: return try MP3Writer(url, rate: source.rate, channels: channels, tags: source.tags, quality: job.quality)
        case .ogg, .opus: return try OpusWriter(url, rate: source.rate, channels: channels, tags: source.tags, quality: job.quality)
        case .flac: return try builtIn(kAudioFormatFLAC, bits: source.bits)
        case .m4a: return try builtIn(kAudioFormatLinearPCM, bits: 24)
        case .wav, .aiff:
            guard source.seconds * source.rate * Double(channels * source.bits / 8) < maximumPCMBytes
            else { throw CodedError(.outputTooLarge) }
            return try builtIn(kAudioFormatLinearPCM, bits: source.bits, isBigEndian: job.output == .aiff)
        default: throw CodedError(.conversionUnsupported)
        }
    }

    private static func items(_ tags: SoundTags) -> [AVMetadataItem] {
        [(AVMetadataIdentifier.commonIdentifierTitle, tags.title), (.commonIdentifierArtist, tags.artist),
         (.commonIdentifierAlbumName, tags.album)].compactMap { identifier, text in
            guard let text else { return nil }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = text as NSString
            item.extendedLanguageTag = "und"
            return item
        }
    }
}

/// A sound file, or the sound of a movie.
private enum Source {
    case file(SoundFile)
    case asset(MediaInfo, AVAssetTrack, AudioStreamBasicDescription, SoundTags)

    init(_ url: URL, _ format: FileFormat, _ limits: Limits, failure: ErrorCode = .inputDamaged) async throws {
        if SoundFile.formats.contains(format) {
            self = .file(try SoundFile(url, limits: limits, failure: failure))
            return
        }
        let info = try await MediaInfo(MediaConverter.asset(url), failure: failure)
        guard !info.isProtected else { throw CodedError(.inputProtected) }
        guard info.seconds <= limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        guard let track = info.audioTrack, let format = info.audioFormat else { throw CodedError(.inputNoAudio) }
        guard (1...64).contains(format.mChannelsPerFrame), (1_000...768_000).contains(format.mSampleRate)
        else { throw CodedError(failure) }
        var tags = SoundTags()
        for item in info.metadata {
            guard let key = item.commonKey else { continue }
            let text: String?
            do { text = SoundTags.clean(try await item.load(.stringValue)) } catch { throw CodedError(failure) }
            switch key {
            case .commonKeyTitle: tags.title = tags.title ?? text
            case .commonKeyArtist: tags.artist = tags.artist ?? text
            case .commonKeyAlbumName: tags.album = tags.album ?? text
            case .commonKeySoftware: break
            default: tags.hasMore = true
            }
        }
        self = .asset(info, track, format, tags)
    }

    var rate: Double {
        switch self {
        case .file(let file): file.rate
        case .asset(_, _, let format, _): min(max(format.mSampleRate, MediaRender.rates.lowerBound), MediaRender.rates.upperBound)
        }
    }
    var channels: Int { switch self { case .file(let file): file.channels; case .asset(_, _, let format, _): Int(format.mChannelsPerFrame) } }
    var seconds: Double { switch self { case .file(let file): file.seconds; case .asset(let info, _, _, _): info.seconds } }
    var tags: SoundTags { switch self { case .file(let file): file.tags; case .asset(_, _, _, let tags): tags } }
    var bits: Int {
        switch self {
        case .file(let file): file.bits
        case .asset(_, _, let format, _): format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel > 16 ? 24 : 16
        }
    }

    func read(channels: Int, progress: @Sendable (Double) -> Void, into pipe: SoundPipe) throws {
        switch self {
        case .file(let file): try file.read(progress: progress, pipe.write)
        case .asset(let info, let track, _, _):
            guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))
            else { throw CodedError(.conversionFailed) }
            try MediaRender.read(info.asset, track, rate: rate, channels: channels, seconds: info.seconds, progress: progress) { samples in
                let count = samples.count / channels
                guard count > 0 else { return }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                      let target = buffer.floatChannelData else { throw CodedError(.conversionFailed) }
                buffer.frameLength = AVAudioFrameCount(count)
                for channel in 0..<channels {
                    for frame in 0..<count { target[channel][frame] = samples[frame * channels + channel] }
                }
                try pipe.write(buffer)
            }
        }
        try pipe.finish()
    }
}
