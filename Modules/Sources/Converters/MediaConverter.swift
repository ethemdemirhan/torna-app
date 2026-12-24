import AVFoundation
import FileSecurity
import Foundation
import Observability

public struct MediaConverter: Converter {
    /// WAV and AIFF store their size in 32 bits.
    private static let maximumPCMBytes = 4_000_000_000.0
    public var component: LogComponent { .media }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        FormatCatalog.outputs(for: input).contains(output) && (Self.fileType(output) != nil || output == .mkv)
            && (Self.fileType(input) != nil || input == .avi)
    }

    static func fileType(_ format: FileFormat) -> AVFileType? {
        switch format {
        case .mov: .mov
        case .mp4: .mp4
        case .m4a: .m4a
        case .wav: .wav
        case .aiff: .aiff
        default: nil
        }
    }

    /// Movies may point to other files. Such references are never followed.
    static func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
        ])
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        try await convert(job, isForeign: job.inputFormat == .avi)
    }

    /// Foreign movies can hold formats that players of MOV and MP4 do not know, so these are encoded again.
    func convert(_ job: ConversionJob, isForeign: Bool) async throws -> Conversion {
        guard let fileType = job.output == .mkv ? .mp4 : Self.fileType(job.output) else { throw CodedError(.conversionUnsupported) }
        let asset = Self.asset(job.input)
        let info = try await MediaInfo(asset, failure: .inputDamaged)
        guard !info.isProtected else { throw CodedError(.inputProtected) }
        guard info.seconds <= job.limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        let isVideo = [.mov, .mp4, .mkv].contains(job.output)
        guard isVideo || info.hasAudio else { throw CodedError(.inputNoAudio) }
        if isForeign { try await Self.checkDecodable(info, picture: false) }

        func export(_ preset: String) async throws -> Bool {
            try await Self.export(asset, preset: preset, to: fileType, at: job.outputURL(), progress: job.progress)
        }
        var notices: [ConversionNotice] = []
        switch job.output {
        case .mov, .mp4:
            let (isPictureKnown, isSoundKnown) = isForeign ? try await Self.known(info) : (true, true)
            if isPictureKnown, !isSoundKnown {
                try await Self.keepPicture(info, to: job.outputURL(), as: fileType, progress: job.progress)
            } else {
                var isDone = false
                if isPictureKnown { isDone = try await export(AVAssetExportPresetPassthrough) }
                if !isDone {
                    try Task.checkCancellation()
                    if isForeign { try await Self.checkDecodable(info) }
                    guard try await export(AVAssetExportPresetHighestQuality) else { throw CodedError(.conversionFailed) }
                    notices.append(.videoReencoded)
                }
            }
        case .mkv: if try await writeMatroska(info, job) { notices.append(.videoReencoded) }
        case .m4a:
            guard try await export(AVAssetExportPresetAppleM4A)
            else { throw CodedError(.conversionFailed) }
        default: try await writePCM(asset, info: info, fileType: fileType, job: job)
        }
        if job.output == .mkv {
            if info.hasDetails || info.hasLocation { notices.append(.metadataDropped) }
            return Conversion(outputs: [job.outputURL()], notices: notices + MediaTools.droppedTracks(info))
        }
        let result = try await MediaInfo(Self.asset(job.outputURL()), failure: .outputInvalid)
        if result.hasLocation { notices.append(.containsLocation) }
        if info.hasDetails, !result.hasDetails { notices.append(.metadataDropped) }
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        try await MovieShape(job.input, job.inputFormat, job.limits).expect(output, job)
    }

    // MARK: Foreign formats

    /// Whether every player of MOV and MP4 can be expected to know picture and sound.
    private static func known(_ info: MediaInfo) async throws -> (picture: Bool, sound: Bool) {
        do {
            let pictures = try await info.videoTrack?.load(.formatDescriptions) ?? [], sounds = try await info.audioTrack?.load(.formatDescriptions) ?? []
            let codecs: Set<AudioFormatID> = [
                kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEGLayer3, kAudioFormatAC3,
                kAudioFormatEnhancedAC3, kAudioFormatAppleLossless]
            return (pictures.allSatisfy { MatroskaRepacker.common.contains($0.mediaSubType.rawValue) },
                    sounds.allSatisfy { codecs.contains($0.audioStreamBasicDescription?.mFormatID ?? 0) })
        } catch { throw CodedError(.inputDamaged) }
    }

    static func checkDecodable(_ info: MediaInfo, picture: Bool = true, sound: Bool = true) async throws {
        for track in [picture ? info.videoTrack : nil, sound ? info.audioTrack : nil].compactMap({ $0 }) {
            let isDecodable: Bool
            do { isDecodable = try await track.load(.isDecodable) } catch { throw CodedError(.inputDamaged) }
            guard isDecodable else { throw CodedError(.inputCodecUnsupported) }
        }
    }

    /// Copies the picture as it is and encodes only the sound.
    private static func keepPicture(
        _ info: MediaInfo, to url: URL, as type: AVFileType, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let video = info.videoTrack, let audio = info.audioTrack, let sound = MediaTools.sound([.init(info: info, span: nil)], .mp4)
        else { throw CodedError(.conversionFailed) }
        let (reader, soundReader): (AVAssetReader, AVAssetReader)
        let writer: AVAssetWriter
        let format: CMFormatDescription?
        do {
            (reader, soundReader) = (try AVAssetReader(asset: info.asset), try AVAssetReader(asset: info.asset))
            writer = try AVAssetWriter(outputURL: url, fileType: type)
            format = try await video.load(.formatDescriptions).first
        } catch { throw CodedError(.conversionFailed) }
        let pictures = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        let sounds = MediaRender.soundOutput([audio], rate: sound.rate, channels: sound.channels)
        let settings = MediaRender.soundSettings(sound, sound.channels, type)
        guard writer.canApply(outputSettings: settings, forMediaType: .audio) else { throw CodedError(.conversionFailed) }
        let inputs = [
            AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format),
            AVAssetWriterInput(mediaType: .audio, outputSettings: settings)]
        inputs[0].transform = info.transform
        for input in inputs { input.expectsMediaDataInRealTime = false }
        guard reader.canAdd(pictures), soundReader.canAdd(sounds), inputs.allSatisfy(writer.canAdd) else { throw CodedError(.conversionFailed) }
        reader.add(pictures)
        soundReader.add(sounds)
        inputs.forEach(writer.add)
        guard reader.startReading(), soundReader.startReading() else { throw CodedError(.inputDamaged) }
        guard writer.startWriting() else { throw CodedError(.conversionFailed) }
        writer.startSession(atSourceTime: .zero)
        do {
            try await Pump.run([
                Pump(writer: writer, input: inputs[0], seconds: info.seconds, progress: progress) { pictures.copyNextSampleBuffer() },
                Pump(writer: writer, input: inputs[1], seconds: info.seconds, progress: { _ in }) { sounds.copyNextSampleBuffer() }])
            guard reader.status == .completed, soundReader.status == .completed else { throw CodedError(.inputDamaged) }
        } catch {
            reader.cancelReading()
            soundReader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw CodedError(.conversionFailed) }
    }

    /// Tries the way without any loss first. Returns whether the picture was encoded again.
    private func writeMatroska(_ info: MediaInfo, _ job: ConversionJob) async throws -> Bool {
        let output = job.outputURL()
        if try await MatroskaWriter.write(info, to: output, progress: job.progress) { return false }
        try await Self.checkDecodable(info)
        let prepared = job.folder.appending(path: "prepared.mp4")
        func finish() async throws -> Bool {
            let next = try await MediaInfo(Self.asset(prepared), failure: .conversionFailed)
            let isDone = try await MatroskaWriter.write(next, to: output) { job.progress(0.9 + $0 * 0.1) }
            do { try FileManager.default.removeItem(at: prepared) } catch { throw CodedError(.tempFolderFailed) }
            return isDone
        }
        // Only the sound is of a kind that MKV players do not know.
        if info.hasVideo, info.hasAudio, info.transform.isIdentity, try await Self.known(info).picture {
            try await Self.keepPicture(info, to: prepared, as: .mp4) { job.progress($0 * 0.9) }
            if try await finish() { return false }
        }
        // Nothing in MKV says which side is up, so the picture itself is turned.
        let composition: AVVideoComposition?
        do {
            composition = info.hasVideo && !info.transform.isIdentity
                ? try await AVMutableVideoComposition.videoComposition(withPropertiesOf: info.asset) : nil
        } catch { throw CodedError(.conversionFailed) }
        guard try await Self.export(
            info.asset, preset: AVAssetExportPresetHighestQuality, to: .mp4, at: prepared, composition: composition,
            progress: { job.progress($0 * 0.9) }), try await finish() else { throw CodedError(.conversionFailed) }
        return info.hasVideo
    }

    /// Returns false when this preset cannot produce the file, so the caller may try another one.
    static func export(
        _ asset: AVAsset, preset: String, to type: AVFileType, at url: URL, metadata: [AVMetadataItem]? = nil,
        composition: AVVideoComposition? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Bool {
        guard await AVAssetExportSession.compatibility(ofExportPreset: preset, with: asset, outputFileType: type),
              let session = AVAssetExportSession(asset: asset, presetName: preset) else { return false }
        session.outputURL = url
        session.outputFileType = type
        if let metadata { session.metadata = metadata }
        if let composition { session.videoComposition = composition }
        let export = Export(session)
        let watcher = Task {
            while !Task.isCancelled {
                progress(export.progress)
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
        defer { watcher.cancel() }
        await withTaskCancellationHandler { await export.run() } onCancel: { export.cancel() }
        try Task.checkCancellation()
        guard export.isCompleted else {
            if FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) } catch { throw CodedError(.tempFolderFailed) }
            }
            return false
        }
        return true
    }

    /// The layout of the file when it fits, otherwise channels without a place in the room.
    private static func layout(_ data: Data?, channels: Int) -> Data {
        if let data, data.count >= MemoryLayout<AudioChannelLayout>.size {
            let count = data.withUnsafeBytes { bytes in
                bytes.bindMemory(to: AudioChannelLayout.self).baseAddress.map { AVAudioChannelLayout(layout: $0).channelCount }
            }
            if count == AVAudioChannelCount(channels) { return data }
        }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    }

    /// Decodes and writes uncompressed samples in small steps.
    private func writePCM(_ asset: AVURLAsset, info: MediaInfo, fileType: AVFileType, job: ConversionJob) async throws {
        guard let track = info.audioTrack, let format = info.audioFormat else { throw CodedError(.inputNoAudio) }
        let isUncompressed = format.mFormatID == kAudioFormatLinearPCM
        // Compressed audio decodes to 16 bits. Floating point becomes 24-bit whole numbers.
        let isFloat = isUncompressed && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let stated = isUncompressed ? (isFloat ? 24 : Int(format.mBitsPerChannel)) : 16
        // AVFoundation throws an exception that Swift cannot catch for any other depth, rate or missing layout.
        let bits = stated <= 16 ? 16 : stated <= 24 ? 24 : 32
        let rate = min(max(format.mSampleRate, MediaRender.rates.lowerBound), MediaRender.rates.upperBound)
        let channels = Int(format.mChannelsPerFrame)
        guard (1...64).contains(channels), (1_000...768_000).contains(format.mSampleRate)
        else { throw CodedError(.inputDamaged) }
        guard info.seconds * rate * Double(channels * bits / 8) < Self.maximumPCMBytes
        else { throw CodedError(.outputTooLarge) }
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: bits, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: job.outputURL(), fileType: fileType)
        } catch { throw CodedError(.conversionFailed) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        settings[AVLinearPCMIsBigEndianKey] = fileType == .aiff
        if channels > 2 { settings[AVChannelLayoutKey] = Self.layout(info.channelLayout, channels: channels) }
        guard reader.canAdd(output), writer.canApply(outputSettings: settings, forMediaType: .audio)
        else { throw CodedError(.conversionFailed) }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw CodedError(.conversionFailed) }
        reader.add(output)
        writer.add(input)
        guard reader.startReading() else { throw CodedError(.inputDamaged) }
        guard writer.startWriting() else { throw CodedError(.conversionFailed) }
        writer.startSession(atSourceTime: .zero)
        do {
            try await OwnThread.run {
                while let buffer = output.copyNextSampleBuffer() {
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw CodedError(.conversionFailed) }
                        try OwnThread.checkCancellation()
                        Thread.sleep(forTimeInterval: 0.002)
                    }
                    try OwnThread.checkCancellation()
                    guard input.append(buffer) else { throw CodedError(.conversionFailed) }
                    job.progress(CMSampleBufferGetPresentationTimeStamp(buffer).seconds / max(info.seconds, 0.001))
                }
            }
            guard reader.status == .completed else { throw CodedError(.inputDamaged) }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw CodedError(.conversionFailed) }
    }
}

/// AVFoundation allows progress and cancellation from any thread but does not declare the class Sendable.
final class Export: @unchecked Sendable {
    private let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
    var progress: Double { Double(session.progress) }
    var isCompleted: Bool { session.status == .completed }
    func cancel() { session.cancelExport() }

    func run() async {
        await withCheckedContinuation { continuation in
            session.exportAsynchronously { continuation.resume() }
        }
    }
}
