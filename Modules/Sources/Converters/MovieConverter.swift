import AVFoundation
import FileSecurity
import Foundation
import ImageIO
import Observability

/// MKV and WEBM. The frames move into a file that macOS knows. The other converters do the rest.
public struct MatroskaConverter: Converter {
    static let inputs: Set<FileFormat> = [.mkv, .webm]
    public var component: LogComponent { .media }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        Self.inputs.contains(input) && FormatCatalog.outputs(for: input).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let file = try MatroskaFile(job.input, limits: job.limits)
        let isMovie = [.mov, .mp4, .mkv, .gif].contains(job.output)
        guard isMovie || file.audio != nil else { throw CodedError(.inputNoAudio) }
        let repacked = job.folder.appending(path: "repacked.mov")
        // Sound alone can be saved even when nobody can decode the picture.
        try await MatroskaRepacker.repack(file, to: repacked, picture: isMovie, sound: job.output != .gif) { job.progress($0 * 0.3) }
        let next = ConversionJob(
            input: repacked, inputFormat: .mov, output: job.output, folder: job.folder, limits: job.limits,
            quality: job.quality, progress: { job.progress(0.3 + $0 * 0.7) })
        var conversion = switch job.output {
        case .gif: try await AnimationConverter().convert(next)
        case .mp3: try await SoundConverter().convert(next)
        default: try await MediaConverter().convert(next, isForeign: true)
        }
        do { try FileManager.default.removeItem(at: repacked) } catch { throw CodedError(.tempFolderFailed) }
        let used = [file.video, file.audio].count { $0 != nil }
        if file.tracks.count > used, isMovie, !conversion.notices.contains(.tracksDropped) { conversion.notices.append(.tracksDropped) }
        if file.hasTitle { conversion.notices.append(.metadataDropped) }
        return conversion
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        try await MovieShape(job.input, job.inputFormat, job.limits).expect(output, job)
    }

    /// The first picture. Only the beginning of the file is looked at.
    static func preview(_ job: ConversionJob) async throws -> URL {
        let file = try MatroskaFile(job.input, limits: job.limits, mostFrames: 600)
        guard file.video != nil else { throw CodedError(.previewUnavailable) }
        let repacked = job.folder.appending(path: "repacked.mov")
        try await MatroskaRepacker.repack(file, to: repacked, sound: false) { _ in }
        return repacked
    }
}

/// What has to be the same before and after.
struct MovieShape {
    var hasVideo = false
    var hasAudio = false
    var seconds = 0.0

    init(_ url: URL, _ format: FileFormat, _ limits: Limits) async throws {
        do {
            switch format {
            case .mkv, .webm:
                let file = try MatroskaFile(url, limits: limits)
                (hasVideo, hasAudio, seconds) = (file.video != nil, file.audio != nil, file.seconds)
            case .gif: (hasVideo, seconds) = (true, try Animation(url, limits).seconds)
            case .mp3: (hasAudio, seconds) = (true, try SoundFile(url, limits: limits).seconds)
            default:
                let info = try await MediaInfo(MediaConverter.asset(url), failure: .outputInvalid)
                (hasVideo, hasAudio, seconds) = (info.hasVideo, info.hasAudio, info.seconds)
            }
        } catch is CancellationError { throw CancellationError() } catch { throw CodedError(.outputInvalid) }
    }

    func expect(_ output: URL, _ job: ConversionJob) async throws {
        var limits = job.limits
        limits.mediaSeconds = limits.mediaSeconds * 1.01 + 1
        let result = try await MovieShape(output, job.output, limits)
        let isMovie = [.mov, .mp4, .mkv, .gif].contains(job.output)
        guard result.hasAudio == (hasAudio && job.output != .gif), result.hasVideo == (hasVideo && isMovie),
              abs(result.seconds - seconds) <= max(0.5, seconds * 0.01) else { throw CodedError(.outputInvalid) }
    }
}

/// The pictures of a GIF file and how long each of them is shown.
struct Animation: @unchecked Sendable {
    private static let maximumFrames = 20_000
    let source: CGImageSource
    let delays: [Double]
    let size: CGSize
    var seconds: Double { delays.reduce(0, +) }

    init(_ url: URL, _ limits: Limits) throws {
        source = try Image.source(url, failure: .inputDamaged)
        let count = CGImageSourceGetCount(source)
        guard count > 0, count <= Self.maximumFrames else { throw CodedError(count > 0 ? .inputTooLong : .inputDamaged) }
        let first = try Image(source, at: 0, failure: .inputDamaged)
        try ImageConverter.checkPixels(first.width, first.height, limits)
        size = CGSize(width: first.width, height: first.height)
        let source = source
        delays = (0..<count).map { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
            // Every browser shows faster pictures at this speed.
            return delay.isFinite && delay > 0.011 ? min(delay, 655) : 0.1
        }
        guard seconds <= limits.mediaSeconds else { throw CodedError(.inputTooLong) }
    }
}

/// Movies as GIF and GIF as movies.
public struct AnimationConverter: Converter {
    private static let mostFrames = 500.0
    private static let longestSide = 480.0
    public var component: LogComponent { .media }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        let isKnown = input == .gif && [.mov, .mp4].contains(output) || output == .gif && [.mov, .mp4, .avi].contains(input)
        return isKnown && FormatCatalog.outputs(for: input).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        if job.output == .gif { return try await animate(job) }
        let animation = try Animation(job.input, job.limits)
        let seconds = animation.seconds
        let scale = min(1, 4_096 / max(animation.size.width, animation.size.height))
        func even(_ side: Double) -> Double { max(2, (side * scale / 2).rounded() * 2) }
        let size = CGSize(width: even(animation.size.width), height: even(animation.size.height))
        // Four bits for every pixel that changes are plenty for so few colours.
        let rate = min(max(size.width * size.height * Double(animation.delays.count) / seconds * 0.2, 200_000), 20_000_000)
        var render = MediaRender(timeline: AVMutableComposition(), audioTrack: nil, videoTrack: nil, seconds: seconds)
        render.picture = .animation(animation, size, .init(bitRate: rate, isHEVC: false))
        try await render.write(to: job.outputURL(), as: job.output == .mov ? .mov : .mp4, progress: job.progress)
        return Conversion(outputs: [job.outputURL()], notices: [.videoReencoded])
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        try await MovieShape(job.input, job.inputFormat, job.limits).expect(output, job)
    }

    /// GIF has 256 colours and stores every picture almost whole. A small picture and few of them keep the file usable.
    private func animate(_ job: ConversionJob) async throws -> Conversion {
        let info = try await MediaInfo(MediaConverter.asset(job.input), failure: .inputDamaged)
        guard !info.isProtected else { throw CodedError(.inputProtected) }
        // A damaged movie may have lost its pictures and still hold sound.
        guard info.hasVideo else { throw CodedError(.inputDamaged) }
        guard info.seconds <= job.limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        try await MediaConverter.checkDecodable(info, sound: false)
        let scale = min(1, Self.longestSide / max(info.size.width, info.size.height))
        // GIF counts in hundredths of a second.
        let delay = max(8, (info.seconds * 100 / Self.mostFrames).rounded(.up), (100 / info.framesPerSecond).rounded())
        let count = max(1, Int((info.seconds * 100 / delay).rounded()))
        let timeline = try MediaTools.timeline([.init(info: info, span: nil)], sound: false)
        let composition = try await MediaTools.upright(timeline, info, CGSize(width: info.size.width * scale, height: info.size.height * scale))
        composition.renderSize = CGSize(width: max(2, (info.size.width * scale / 2).rounded() * 2), height: max(2, (info.size.height * scale / 2).rounded() * 2))
        composition.renderScale = 1
        composition.frameDuration = CMTime(value: Int64(delay), timescale: 100)
        let tracks: [AVAssetTrack]
        let reader: AVAssetReader
        do {
            tracks = try await timeline.loadTracks(withMediaType: .video)
            reader = try AVAssetReader(asset: timeline)
        } catch { throw CodedError(.conversionFailed) }
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = composition
        guard reader.canAdd(output) else { throw CodedError(.conversionFailed) }
        reader.add(output)
        guard reader.startReading(), let target = CGImageDestinationCreateWithURL(job.outputURL() as CFURL, Image.type(.gif) as CFString, count, nil)
        else { throw CodedError(.conversionFailed) }
        CGImageDestinationSetProperties(target, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay / 100]] as CFDictionary
        let next = StallGuard(reader, seconds: job.limits.frameSeconds).reading(output)
        try await OwnThread.run {
            defer { reader.cancelReading() }
            var last: CGImage?
            var added = 0
            // The destination was promised an exact number of pictures.
            while added < count {
                try OwnThread.checkCancellation()
                try autoreleasepool {
                    if let buffer = next() {
                        guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
                        last = try Self.image(pixels)
                    } else { guard reader.status == .completed, last != nil else { throw CodedError(.inputDamaged) } }
                    guard let last else { return }
                    CGImageDestinationAddImage(target, last, properties)
                    added += 1
                    job.progress(0.9 * Double(added) / Double(count))
                }
            }
            guard CGImageDestinationFinalize(target) else { throw CodedError(.conversionFailed) }
        }
        return Conversion(outputs: [job.outputURL()], notices: [.animationReduced])
    }

    private static func image(_ pixels: CVPixelBuffer) throws -> CGImage {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let image = CGContext(
            data: CVPixelBufferGetBaseAddress(pixels), width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
        else { throw CodedError(.conversionFailed) }
        return image
    }
}
