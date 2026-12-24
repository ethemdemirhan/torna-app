import AVFoundation
import CoreImage
import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import ToolPlan
import UniformTypeIdentifiers

/// Tools for movies and sounds.
enum MediaTools {
    /// Encoders work on blocks of 16 pixels.
    private static let smallestSide = 16
    private static let highestRate = 120.0
    /// Differences between a requested time and the end of a file that are only rounding.
    private static let tolerance = 0.1

    struct Piece {
        let info: MediaInfo
        /// Nil for everything.
        let span: TimeSpan?
    }

    static func open(_ input: ToolJob.Input, _ job: ToolJob) async throws -> MediaInfo {
        let info = try await MediaInfo(MediaConverter.asset(input.url), failure: .inputDamaged)
        guard !info.isProtected else { throw CodedError(.inputProtected) }
        guard info.seconds <= job.limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        let longest = Double(ToolPlan.maximumSide)
        guard info.size.width <= longest, info.size.height <= longest,
              info.size.width * info.size.height <= Double(job.limits.videoPixels) else { throw CodedError(.inputTooManyPixels) }
        // A movie without a picture, or a sound file that holds only a picture.
        let isVideo = ToolCatalog.video.contains(input.format)
        guard isVideo ? info.hasVideo : info.hasAudio else { throw CodedError(isVideo ? .inputDamaged : .inputNoAudio) }
        return info
    }

    static func inspect(_ job: ToolJob) async throws -> ToolReport {
        let input = try job.first()
        let info = try await open(input, job)
        let isVideo = ToolCatalog.video.contains(input.format)
        return ToolReport(entries: [], media: MediaFacts(
            seconds: info.seconds, width: isVideo ? Int(info.size.width) : 0, height: isVideo ? Int(info.size.height) : 0,
            hasSound: info.hasAudio, framesPerSecond: isVideo ? info.framesPerSecond : 0))
    }

    static func apply(_ job: ToolJob) async throws -> Conversion {
        let input = try job.first()
        let info = try await open(input, job)
        switch job.plan {
        case .trim(let span):
            return try await render([.init(info: info, span: try check(span, info))], job)
        case .speed(let factor):
            return try await render([.init(info: info, span: nil)], job, speed: factor)
        case .crop(let area):
            return try await render([.init(info: info, span: nil)], job, crop: area)
        case .join: return try await join(info, job)
        case .splitMedia(let cuts): return try await split(info, cuts, job)
        case .snapshot(let time): return try await snapshot(info, at: time, job)
        case .mute: return try await mute(info, job)
        case .normalize(let level):
            guard let track = info.audioTrack else { throw CodedError(.inputNoAudio) }
            let (rate, channels) = soundShape(info)
            let meter = try await OwnThread.run {
                var meter = LoudnessMeter(channels: channels, rate: rate)
                try MediaRender.read(
                    info.asset, track, rate: rate, channels: channels, seconds: info.seconds,
                    progress: { job.progress($0 / 2) }) { meter.add($0) }
                return meter
            }
            return try await render(
                [.init(info: info, span: nil)], job, filter: SoundFilter(gain: meter.gain(to: level)),
                progress: { job.progress(0.5 + $0 / 2) })
        case .channels(let change):
            return try await render([.init(info: info, span: nil)], job, filter: SoundFilter(change: change))
        case .redactMedia(let redaction): return try await redact(info, redaction, job)
        case .audioToVideo(let style): return try await soundPicture(info, style, job)
        case .compress(let compression): return try await compress(info, input.url, compression, job)
        default: throw CodedError(.conversionUnsupported)
        }
    }

    private static func check(_ span: TimeSpan, _ info: MediaInfo) throws -> TimeSpan {
        guard span.end <= info.seconds + tolerance else { throw CodedError(.timeOutOfRange) }
        let span = TimeSpan(start: span.start, end: min(span.end, info.seconds))
        guard span.seconds >= TimeSpan.minimumSeconds / 2 else { throw CodedError(.timeOutOfRange) }
        return span
    }

    // MARK: Timeline

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90_000) }

    /// Puts the main picture and sound of the pieces one after another.
    static func timeline(_ pieces: [Piece], speed: Double = 1, sound: Bool = true) throws -> AVComposition {
        let timeline = AVMutableComposition()
        func track(_ kind: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = timeline.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw CodedError(.conversionFailed) }
            return track
        }
        let video = pieces.contains { $0.info.hasVideo } ? try track(.video) : nil
        let audio = sound && pieces.contains { $0.info.hasAudio } ? try track(.audio) : nil
        if pieces.count == 1 { video?.preferredTransform = pieces[0].info.transform }

        var position = CMTime.zero
        for piece in pieces {
            let whole = CMTimeRange(start: .zero, end: time(piece.info.seconds))
            let range = piece.span.map { CMTimeRange(start: time($0.start), end: time($0.end)) } ?? whole
            for (source, available, target) in [
                (piece.info.videoTrack, piece.info.videoRange, video), (piece.info.audioTrack, piece.info.audioRange, audio),
            ] {
                guard let source, let target else { continue }
                // Tracks may start later or end earlier than the file.
                let part = range.intersection(available)
                guard part.isValid, part.duration > .zero else { continue }
                do { try target.insertTimeRange(part, of: source, at: position + (part.start - range.start)) } catch {
                    throw CodedError(.inputDamaged)
                }
            }
            position = position + range.duration
        }
        if speed != 1 {
            timeline.scaleTimeRange(
                CMTimeRange(start: .zero, duration: timeline.duration), toDuration: time(timeline.duration.seconds / speed))
        }
        // The copy cannot change any more, so it may be read by several threads.
        guard let fixed = timeline.copy() as? AVComposition else { throw CodedError(.internalError) }
        return fixed
    }

    // MARK: Encoding

    private static func soundShape(_ info: MediaInfo) -> (rate: Double, channels: Int) {
        let rate = info.audioFormat?.mSampleRate ?? 44_100
        return (MediaRender.rates.contains(rate) ? rate : 48_000, min(max(Int(info.audioFormat?.mChannelsPerFrame ?? 2), 1), 2))
    }

    /// Compressed sound supports fewer rates than uncompressed sound.
    static func sound(_ pieces: [Piece], _ output: FileFormat) -> MediaRender.Sound? {
        guard let info = pieces.map(\.info).first(where: \.hasAudio) else { return nil }
        var (rate, channels) = soundShape(info)
        if pieces.contains(where: { $0.info.hasAudio && soundShape($0.info).channels > channels }) { channels = 2 }
        let isUncompressed = [.wav, .aiff].contains(output)
        if !isUncompressed, ![8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000].contains(rate) { rate = 48_000 }
        if pieces.contains(where: { ($0.info.audioFormat?.mSampleRate ?? 0) > rate * MediaRender.steepest }) { rate = 48_000 }
        var bits = 16
        if let format = info.audioFormat, format.mFormatID == kAudioFormatLinearPCM {
            bits = format.mFormatFlags & kAudioFormatFlagIsFloat != 0 || format.mBitsPerChannel > 16 ? 24 : 16
        }
        let source = info.audioFormat?.mFormatID == kAudioFormatLinearPCM ? 0 : info.audioBitRate
        return MediaRender.Sound(rate: rate, channels: channels, bitRate: max(source, Double(channels) * 96_000), bits: bits)
    }

    private static func isHEVC(_ info: MediaInfo, _ size: CGSize) -> Bool { info.isHEVC || max(size.width, size.height) > 4_096 }

    /// Room for the loss of a second compression, but not for a file many times larger than its source.
    private static func editingRate(_ pieces: [Piece], _ size: CGSize, _ framesPerSecond: Double, _ isHEVC: Bool) -> Double {
        let source = pieces.map(\.info.videoBitRate).max() ?? 0
        let good = Double(size.width * size.height) * framesPerSecond * (isHEVC ? 0.07 : 0.11)
        return min(max(source * 1.3, good, 200_000), 200_000_000)
    }

    private static func even(_ size: CGSize) -> CGSize {
        CGSize(width: max(2, (size.width / 2).rounded(.down) * 2), height: max(2, (size.height / 2).rounded(.down) * 2))
    }

    private static func finish(_ composition: AVMutableVideoComposition, _ size: CGSize, _ framesPerSecond: Double) {
        composition.renderSize = even(size)
        composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        composition.frameDuration = CMTime(seconds: 1 / min(max(framesPerSecond, 1), highestRate), preferredTimescale: 90_000)
        // One colour space for everything, so high dynamic range becomes normal range.
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    }

    static func upright(_ timeline: AVComposition, _ info: MediaInfo, _ size: CGSize, speed: Double = 1) async throws
        -> AVMutableVideoComposition {
        let composition: AVMutableVideoComposition
        // Immutable, only not declared as such.
        nonisolated(unsafe) let timeline = timeline
        do { composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: timeline) } catch {
            throw CodedError(.conversionFailed)
        }
        finish(composition, size, min(info.framesPerSecond * max(speed, 1), max(60, info.framesPerSecond)))
        return composition
    }

    static func droppedTracks(_ info: MediaInfo) -> [ConversionNotice] {
        info.trackCount > (info.hasVideo ? 1 : 0) + (info.hasAudio ? 1 : 0) ? [.tracksDropped] : []
    }

    private static func notices(_ info: MediaInfo, keepsDetails: Bool = true) -> [ConversionNotice] {
        var notices = droppedTracks(info)
        if let channels = info.audioFormat?.mChannelsPerFrame, channels > 2 { notices.append(.soundReduced) }
        if keepsDetails, info.hasLocation { notices.append(.containsLocation) }
        return notices
    }

    /// The common way: decode, change, encode.
    private static func render(
        _ pieces: [Piece], _ job: ToolJob, number: Int = 1, speed: Double = 1, crop: UnitRect? = nil,
        redactions: [TimedRedaction] = [], filter: SoundFilter = SoundFilter(), keepsDetails: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Conversion {
        guard let info = pieces.first?.info, let type = MediaConverter.fileType(job.output) else { throw CodedError(.internalError) }
        let timeline = try timeline(pieces, speed: speed)
        let seconds = timeline.duration.seconds
        guard seconds > 0 else { throw CodedError(.timeOutOfRange) }
        guard seconds <= job.limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        let isVideo = ToolCatalog.video.contains(job.output)
        var render = MediaRender(
            timeline: timeline, audioTrack: timeline.tracks(withMediaType: .audio).first,
            videoTrack: timeline.tracks(withMediaType: .video).first, seconds: seconds)
        render.metadata = keepsDetails ? info.metadata : []
        if var sound = sound(pieces, job.output) {
            sound.filter = filter
            render.sound = sound
        }
        if isVideo {
            var size = info.size
            let composition: AVMutableVideoComposition
            if pieces.count > 1 { composition = try joined(pieces, timeline) } else if crop != nil || !redactions.isEmpty {
                composition = try await painted(timeline, info, crop: crop, redactions)
                size = composition.renderSize
            } else { composition = try await upright(timeline, info, size, speed: speed) }
            let isHEVC = isHEVC(info, size)
            render.picture = .movie(composition, .init(
                bitRate: editingRate(pieces, size, 1 / composition.frameDuration.seconds, isHEVC), isHEVC: isHEVC))
        }
        try await render.write(to: job.outputURL(number), as: type, progress: progress ?? job.progress)
        return Conversion(
            outputs: [job.outputURL(number)], notices: notices(info, keepsDetails: keepsDetails) + (isVideo ? [.videoReencoded] : []))
    }

    // MARK: Crop and Redact

    private static func painted(
        _ timeline: AVComposition, _ info: MediaInfo, crop: UnitRect?, _ redactions: [TimedRedaction]
    ) async throws -> AVMutableVideoComposition {
        let full = CGRect(origin: .zero, size: info.size)
        let area = (crop ?? .full).pixels(width: Int(full.width), height: Int(full.height))
        guard crop == nil || min(area.width, area.height) >= smallestSide else { throw CodedError(.toolPlanInvalid) }
        let target = flipped(area, full)
        // An output frame can show a source frame that began a moment earlier.
        let frame = 1 / min(max(info.framesPerSecond, 1), highestRate)
        let marks = redactions.map { mark in
            (area: flipped(mark.redaction.area.pixels(width: Int(full.width), height: Int(full.height)), full), style: mark.redaction.style,
             start: mark.span.start - 2 * frame, end: mark.span.end + 2 * frame)
        }
        let composition: AVMutableVideoComposition
        nonisolated(unsafe) let timeline = timeline
        do {
            composition = try await AVMutableVideoComposition.videoComposition(with: timeline) { request in
                let seconds = request.compositionTime.seconds
                var image = request.sourceImage
                for mark in marks where seconds >= mark.start && seconds < mark.end { image = hide(mark.area, mark.style, in: image) }
                image = image.transformed(by: CGAffineTransform(translationX: -target.minX, y: -target.minY))
                request.finish(with: image, context: nil)
            }
        } catch { throw CodedError(.conversionFailed) }
        finish(composition, target.size, info.framesPerSecond)
        return composition
    }

    /// Core Image measures from the lower left corner.
    private static func flipped(_ area: PixelRect, _ full: CGRect) -> CGRect {
        CGRect(x: Double(area.x), y: full.height - Double(area.y + area.height), width: Double(area.width), height: Double(area.height))
    }

    private static func hide(_ area: CGRect, _ style: Redaction.Style, in image: CIImage) -> CIImage {
        let cover: CIImage = switch style {
        case .solid: CIImage(color: .black)
        case .pixelate: image.cropped(to: area).clampedToExtent().applyingFilter("CIPixellate", parameters: [
            kCIInputScaleKey: max(area.width, area.height) / 6, kCIInputCenterKey: CIVector(x: area.midX, y: area.midY)])
        case .blur: image.cropped(to: area).clampedToExtent().applyingGaussianBlur(sigma: max(area.width, area.height) / 8)
        }
        return cover.cropped(to: area).composited(over: image)
    }

    private static func redact(_ info: MediaInfo, _ redaction: MediaRedaction, _ job: ToolJob) async throws -> Conversion {
        guard redaction.areas.isEmpty || info.hasVideo && ToolCatalog.video.contains(job.output) else { throw CodedError(.toolPlanInvalid) }
        guard redaction.silences.isEmpty || info.hasAudio else { throw CodedError(.inputNoAudio) }
        let spans = redaction.silences + redaction.areas.map(\.span)
        guard spans.allSatisfy({ $0.end <= info.seconds + tolerance }) else { throw CodedError(.timeOutOfRange) }
        return try await render(
            [.init(info: info, span: nil)], job, redactions: redaction.areas,
            filter: SoundFilter(silences: redaction.silences), keepsDetails: false)
    }

    // MARK: Join and Split

    private static func join(_ first: MediaInfo, _ job: ToolJob) async throws -> Conversion {
        var pieces = [Piece(info: first, span: nil)]
        for input in job.inputs.dropFirst() {
            try Task.checkCancellation()
            pieces.append(Piece(info: try await open(input, job), span: nil))
        }
        var conversion = try await render(pieces, job)
        for piece in pieces.dropFirst() {
            conversion.notices += notices(piece.info, keepsDetails: false).filter { !conversion.notices.contains($0) }
        }
        return conversion
    }

    /// Every movie is shown completely, in the middle of the size of the first one.
    private static func joined(_ pieces: [Piece], _ timeline: AVComposition) throws -> AVMutableVideoComposition {
        guard let track = timeline.tracks(withMediaType: .video).first, let first = pieces.first else { throw CodedError(.conversionFailed) }
        let size = even(first.info.size)
        let composition = AVMutableVideoComposition()
        var position = CMTime.zero
        composition.instructions = pieces.map { piece in
            let info = piece.info
            let origin = CGRect(origin: .zero, size: info.videoTrack == nil ? .zero : naturalSize(info)).applying(info.transform).origin
            let scale = min(size.width / info.size.width, size.height / info.size.height)
            let transform = info.transform
                .concatenating(CGAffineTransform(translationX: -origin.x, y: -origin.y))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(
                    translationX: (size.width - info.size.width * scale) / 2, y: (size.height - info.size.height * scale) / 2))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(transform, at: position)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: position, duration: time(info.seconds))
            instruction.layerInstructions = [layer]
            position = instruction.timeRange.end
            return instruction
        }
        finish(composition, size, pieces.map(\.info.framesPerSecond).max() ?? 30)
        return composition
    }

    /// Size before the picture is turned upright.
    private static func naturalSize(_ info: MediaInfo) -> CGSize {
        let size = CGRect(origin: .zero, size: info.size).applying(info.transform.inverted())
        return CGSize(width: abs(size.width), height: abs(size.height))
    }

    private static func split(_ info: MediaInfo, _ cuts: [Double], _ job: ToolJob) async throws -> Conversion {
        let spans = TimelineEdit.parts(cuts, seconds: info.seconds)
        guard let last = spans.last, last.seconds >= TimeSpan.minimumSeconds / 2 else { throw CodedError(.timeOutOfRange) }
        var result = Conversion(outputs: [], notices: [])
        for (index, span) in spans.enumerated() {
            let (done, share) = (span.start / info.seconds, span.seconds / info.seconds)
            let part = try await render([.init(info: info, span: span)], job, number: index + 1) {
                job.progress(done + $0 * share)
            }
            result.outputs += part.outputs
            result.notices = part.notices
        }
        return result
    }

    // MARK: Snapshot and Mute

    private static func snapshot(_ info: MediaInfo, at seconds: Double, _ job: ToolJob) async throws -> Conversion {
        guard seconds <= info.seconds + tolerance else { throw CodedError(.timeOutOfRange) }
        let generator = AVAssetImageGenerator(asset: info.asset)
        generator.appliesPreferredTrackTransform = true
        // The end of the last frame is not a frame of its own.
        let latest = max(info.videoRange.start.seconds, info.videoRange.end.seconds - 0.5 / max(info.framesPerSecond, 1))
        let time = time(min(max(seconds, info.videoRange.start.seconds), latest))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image: CGImage
        do { image = try await generator.image(at: time).image } catch is CancellationError { throw CancellationError() } catch {
            throw CodedError(.inputDamaged)
        }
        // Drawn again as plain sRGB with 8 bits, which every program shows alike.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CodedError(.conversionFailed) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let picture = context.makeImage(), let target = CGImageDestinationCreateWithURL(
            job.outputURL() as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw CodedError(.conversionFailed) }
        CGImageDestinationAddImage(target, picture, nil)
        guard CGImageDestinationFinalize(target) else { throw CodedError(.conversionFailed) }
        return Conversion(outputs: [job.outputURL()], notices: [])
    }

    private static func mute(_ info: MediaInfo, _ job: ToolJob) async throws -> Conversion {
        guard info.hasAudio else { throw CodedError(.inputNoAudio) }
        guard let type = MediaConverter.fileType(job.output) else { throw CodedError(.internalError) }
        let timeline = try timeline([.init(info: info, span: nil)], sound: false)
        // The picture is copied as it is.
        guard try await MediaConverter.export(
            timeline, preset: AVAssetExportPresetPassthrough, to: type, at: job.outputURL(), metadata: info.metadata, progress: job.progress)
        else { throw CodedError(.conversionFailed) }
        return Conversion(
            outputs: [job.outputURL()], notices: droppedTracks(info) + (info.hasLocation ? [.containsLocation] : []))
    }

    // MARK: Audio to Video

    private static func soundPicture(_ info: MediaInfo, _ style: SoundPicture, _ job: ToolJob) async throws -> Conversion {
        guard let track = info.audioTrack else { throw CodedError(.inputNoAudio) }
        let peaks = try await OwnThread.run {
            try Waveform.peaks(info.asset, track, seconds: info.seconds, count: 320) { job.progress($0 * 0.3) }
        }
        let picture = try Waveform.draw(peaks, width: 1_280, height: 720, wave: style.wave, background: style.background)
        let timeline = try timeline([.init(info: info, span: nil)])
        var render = MediaRender(
            timeline: timeline, audioTrack: timeline.tracks(withMediaType: .audio).first, videoTrack: nil, seconds: timeline.duration.seconds)
        render.sound = sound([.init(info: info, span: nil)], job.output)
        render.picture = .still(picture, .init(bitRate: 400_000, isHEVC: false))
        render.metadata = info.metadata
        try await render.write(to: job.outputURL(), as: .mp4) { job.progress(0.3 + $0 * 0.7) }
        return Conversion(outputs: [job.outputURL()], notices: notices(info))
    }

    // MARK: Compress

    private static func compress(_ info: MediaInfo, _ url: URL, _ compression: Compression, _ job: ToolJob) async throws -> Conversion {
        let source: Int64
        do { source = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) } catch { throw CodedError(.internalError) }
        let conversion = ToolCatalog.video.contains(job.output)
            ? try await compressMovie(info, source, compression, job) : try await compressSound(info, source, compression, job)
        guard try size(job.outputURL()) < source else { throw CodedError(.compressionNoGain) }
        return conversion
    }

    private static func size(_ url: URL) throws -> Int64 {
        do { return Int64(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0) } catch {
            throw CodedError(.outputInvalid)
        }
    }

    /// Tries again with a lower rate, because encoders only come close to the rate they are asked for.
    private static func approach(
        _ target: Int64, _ first: Double, lowest: Double, _ job: ToolJob, _ encode: (Double, @escaping @Sendable (Double) -> Void) async throws -> Void
    ) async throws {
        let attempts = 4
        var rate = first
        for attempt in 0..<attempts {
            // Nobody knows how many attempts are needed, so each one gets half of the rest.
            let done = 1 - pow(0.5, Double(attempt))
            try await encode(max(rate, lowest)) { job.progress(done + $0 * (1 - done) / 2) }
            let made = try size(job.outputURL())
            if made <= target { return }
            guard rate > lowest else { break }
            do { try FileManager.default.removeItem(at: job.outputURL()) } catch { throw CodedError(.tempFolderFailed) }
            rate *= Double(target) / Double(made) * 0.93
        }
        throw CodedError(.compressionTargetUnreachable)
    }

    private static func compressMovie(_ info: MediaInfo, _ source: Int64, _ compression: Compression, _ job: ToolJob) async throws -> Conversion {
        let timeline = try timeline([.init(info: info, span: nil)])
        let pieces = [Piece(info: info, span: nil)]
        guard let type = MediaConverter.fileType(job.output) else { throw CodedError(.internalError) }
        let frames = min(info.framesPerSecond, 60)
        let isHEVC = isHEVC(info, info.size)
        let pixels = Double(info.size.width * info.size.height)
        /// Bits per pixel below which a smaller picture looks better than a full-size one.
        let thinnest = isHEVC ? 0.018 : 0.028

        func encode(_ rate: Double, sound soundRate: Double, _ progress: @escaping @Sendable (Double) -> Void) async throws {
            var size = info.size
            let affordable = rate / (frames * thinnest)
            if affordable < pixels {
                let longest = max(size.width, size.height)
                let scale = max((affordable / pixels).squareRoot(), min(1, 320 / longest))
                size = CGSize(width: size.width * scale, height: size.height * scale)
            }
            let composition = try await upright(timeline, info, info.size)
            if size != info.size { try scale(composition, timeline, info, to: even(size)) }
            composition.frameDuration = CMTime(seconds: 1 / frames, preferredTimescale: 90_000)
            var render = MediaRender(
                timeline: timeline, audioTrack: timeline.tracks(withMediaType: .audio).first,
                videoTrack: timeline.tracks(withMediaType: .video).first, seconds: timeline.duration.seconds)
            render.metadata = info.metadata
            render.picture = .movie(composition, .init(bitRate: rate, isHEVC: isHEVC))
            render.sound = sound(pieces, job.output)
            render.sound?.bitRate = soundRate
            try await render.write(to: job.outputURL(), as: type, progress: progress)
        }

        switch compression {
        case .quality(let quality):
            let wanted = pixels * frames * (0.015 + quality * 0.12) * (isHEVC ? 0.65 : 1)
            let rate = max(50_000, info.videoBitRate > 0 ? min(wanted, info.videoBitRate * 0.9) : wanted)
            try await encode(rate, sound: 64_000 + quality * 96_000, job.progress)
        case .targetBytes(let bytes):
            guard bytes < source else { throw CodedError(.compressionNoGain) }
            let total = Double(bytes) * 8 / timeline.duration.seconds
            let sound = info.hasAudio ? min(128_000, max(32_000, total * 0.15)) : 0
            let lowest = 30_000.0
            guard total * 0.95 > lowest + sound else { throw CodedError(.compressionTargetUnreachable) }
            try await approach(bytes, total * 0.95 - sound, lowest: lowest, job) { try await encode($0, sound: sound, $1) }
        }
        return Conversion(outputs: [job.outputURL()], notices: notices(info))
    }

    private static func scale(
        _ composition: AVMutableVideoComposition, _ timeline: AVComposition, _ info: MediaInfo, to size: CGSize
    ) throws {
        guard let track = timeline.tracks(withMediaType: .video).first else { throw CodedError(.conversionFailed) }
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let origin = CGRect(origin: .zero, size: naturalSize(info)).applying(info.transform).origin
        layer.setTransform(info.transform
            .concatenating(CGAffineTransform(translationX: -origin.x, y: -origin.y))
            .concatenating(CGAffineTransform(scaleX: size.width / info.size.width, y: size.height / info.size.height)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: timeline.duration)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        composition.renderSize = size
    }

    private static func compressSound(_ info: MediaInfo, _ source: Int64, _ compression: Compression, _ job: ToolJob) async throws -> Conversion {
        let pieces = [Piece(info: info, span: nil)]
        let timeline = try timeline(pieces)
        guard let base = sound(pieces, job.output) else { throw CodedError(.inputNoAudio) }
        func encode(_ rate: Double, _ progress: @escaping @Sendable (Double) -> Void) async throws {
            var render = MediaRender(
                timeline: timeline, audioTrack: timeline.tracks(withMediaType: .audio).first, videoTrack: nil, seconds: timeline.duration.seconds)
            render.metadata = info.metadata
            var sound = base
            sound.bitRate = rate
            // Low rates only work with fewer samples per second.
            let perChannel = rate / Double(base.channels)
            if perChannel < 32_000, base.rate > 24_000 { sound.rate = 22_050 }
            if perChannel < 16_000, base.rate > 8_000 { sound.rate = 8_000 }
            render.sound = sound
            try await render.write(to: job.outputURL(), as: .m4a, progress: progress)
        }
        switch compression {
        case .quality(let quality): try await encode((32_000 + quality * 96_000) * Double(base.channels), job.progress)
        case .targetBytes(let bytes):
            guard bytes < source else { throw CodedError(.compressionNoGain) }
            let lowest = 8_000.0 * Double(base.channels)
            try await approach(bytes, Double(bytes) * 8 / info.seconds * 0.95, lowest: lowest, job) { try await encode($0, $1) }
        }
        return Conversion(outputs: [job.outputURL()], notices: notices(info))
    }

    // MARK: Output check

    static func verify(_ conversion: Conversion, for job: ToolJob) async throws {
        if case .snapshot = job.plan {
            guard conversion.outputs.count == 1 else { throw CodedError(.outputInvalid) }
            return try ImageTools.verify(conversion, for: job)
        }
        var source: [MediaInfo] = []
        for input in job.inputs { source.append(try await MediaInfo(MediaConverter.asset(input.url), failure: .outputInvalid)) }
        guard let first = source.first else { throw CodedError(.outputInvalid) }
        let expected: [Double] = switch job.plan {
        case .trim(let span): [min(span.end, first.seconds) - span.start]
        case .speed(let factor): [first.seconds / factor]
        case .join: [source.reduce(0) { $0 + $1.seconds }]
        case .splitMedia(let cuts): TimelineEdit.parts(cuts, seconds: first.seconds).map(\.seconds)
        default: [first.seconds]
        }
        let isMuted = if case .mute = job.plan { true } else { false }
        guard conversion.outputs.count == expected.count else { throw CodedError(.outputInvalid) }
        for (url, seconds) in zip(conversion.outputs, expected) {
            let result = try await MediaInfo(MediaConverter.asset(url), failure: .outputInvalid)
            // A part of a movie may lie behind the end of its sound.
            let hasSound = expected.count > 1 || result.hasAudio == (!isMuted && source.contains(where: \.hasAudio))
            guard result.hasVideo == ToolCatalog.video.contains(job.output), hasSound,
                  abs(result.seconds - seconds) <= max(0.3, seconds * 0.01) else { throw CodedError(.outputInvalid) }
        }
    }
}
