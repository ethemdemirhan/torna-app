import AVFoundation
import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import ToolPlan

/// First image, page or an early frame as raw pixels.
enum PreviewRenderer {
    static func component(for format: FileFormat) -> LogComponent? {
        switch format {
        case .jpg, .png, .heic, .tiff, .bmp, .webp, .avif, .gif, .svg: .image
        case .pdf: .pdf
        case .txt, .md, .docx, .xlsx, .xls, .ods, .csv, .tsv, .srt, .vtt, .rtf, .rtfd, .html, .epub, .pages, .pptx, .ppt: .document
        case .mov, .mp4, .mkv, .webm, .avi, .wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus: .media
        case .zip, .tar, .gz: nil
        }
    }

    static func render(_ job: ConversionJob) async throws -> Data {
        let side = job.limits.previewSide
        let image: CGImage
        switch job.inputFormat {
        case .svg: image = try SVGConverter.render(SVGConverter.open(job.input).picture, side: Double(side), isOpaque: false)
        case .jpg, .png, .heic, .tiff, .bmp, .webp, .avif, .gif:
            let (source, first) = try ImageConverter.open(job)
            guard let picture = CGImageSourceCreateThumbnailAtIndex(source, first.index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
            ] as CFDictionary) else { throw CodedError(.inputDamaged) }
            image = picture
        case .pdf: image = try firstPage(job.input, job.limits, password: job.password)
        case .xlsx, .xls, .ods, .csv, .tsv:
            try TableConverter.preview(job)
            image = try firstPage(job.outputURL(), job.limits)
        case .pages: image = try PagesConverter.render(job)
        case .txt, .md, .docx, .srt, .vtt, .rtf, .rtfd, .html, .epub, .pptx, .ppt:
            let document = try DocumentConverter.read(job)
            guard document.hasText else { throw CodedError(.inputNoText) }
            try PDFWriter.write(document, to: job.outputURL(), progress: { _ in })
            image = try firstPage(job.outputURL(), job.limits)
        case .mov, .mp4, .avi: image = try await frame(job.input, side: side)
        case .mkv, .webm: image = try await frame(MatroskaConverter.preview(job), side: side)
        case .wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus: image = try await wave(job)
        case .zip, .tar, .gz: throw CodedError(.previewUnavailable)
        }
        return try pixels(of: image, side: side).encoded()
    }

    /// One small picture per page. Long documents get smaller ones, so that the answer stays below 50 MB.
    static func pages(_ job: ConversionJob) throws -> [Data] {
        let document = try PDFSource.open(job.input, limits: job.limits, readsText: false, password: job.password)
        let side = document.pageCount <= 300 ? 180 : 70
        return try (0..<document.pageCount).map { index in
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let page = document.page(at: index) else { throw CodedError(.inputDamaged) }
                let image = try PDFSource.render(page, dotsPerInch: 40, maximumPixels: Double(side * side * 2))
                job.progress(Double(index + 1) / Double(document.pageCount))
                return try pixels(of: image, side: side).encoded()
            }
        }
    }

    private static func firstPage(_ url: URL, _ limits: Limits, password: String? = nil) throws -> CGImage {
        let document = try PDFSource.open(url, limits: limits, readsText: false, password: password)
        guard let page = document.page(at: 0) else { throw CodedError(.inputDamaged) }
        return try PDFSource.render(page, dotsPerInch: 100, maximumPixels: Double(limits.previewSide * limits.previewSide))
    }

    private static func frame(_ url: URL, side: Int) async throws -> CGImage {
        let asset = MediaConverter.asset(url)
        do {
            let info = try await MediaInfo(asset, failure: .inputDamaged)
            guard info.hasVideo else { throw CodedError(.previewUnavailable) }
            let seconds = info.seconds
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: side, height: side)
            // The very first frame is often black.
            let time = CMTime(seconds: seconds.isFinite ? min(1, seconds / 10) : 0, preferredTimescale: 600)
            return try await generator.image(at: time).image
        } catch let error as CodedError { throw error } catch is CancellationError { throw CancellationError() } catch {
            throw CodedError(.inputDamaged)
        }
    }

    /// Gray, so that it can be seen on light and dark windows.
    private static func wave(_ job: ConversionJob) async throws -> CGImage {
        if SoundFile.formats.contains(job.inputFormat) {
            let file = try SoundFile(job.input, limits: job.limits)
            return try draw(await OwnThread.run { try Waveform.peaks(file, count: 500, progress: job.progress) })
        }
        let asset = MediaConverter.asset(job.input)
        let info = try await MediaInfo(asset, failure: .inputDamaged)
        guard !info.isProtected else { throw CodedError(.inputProtected) }
        guard info.seconds <= job.limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        guard let track = info.audioTrack else { throw CodedError(.inputNoAudio) }
        return try draw(await OwnThread.run {
            try Waveform.peaks(asset, track, seconds: info.seconds, count: 500, progress: job.progress)
        })
    }

    private static func draw(_ peaks: [Float]) throws -> CGImage {
        try Waveform.draw(
            peaks, width: 1_000, height: 200, wave: PlanColor(red: 0.45, green: 0.5, blue: 0.6), background: nil)
    }

    private static func pixels(of image: CGImage, side: Int) throws -> RawPicture {
        let scale = min(1, Double(side) / Double(max(image.width, image.height)))
        let width = min(side, max(1, Int((Double(image.width) * scale).rounded())))
        let height = min(side, max(1, Int((Double(image.height) * scale).rounded())))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CodedError(.conversionFailed) }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data else { throw CodedError(.conversionFailed) }
        return RawPicture(width: width, height: height, pixels: Data(bytes: bytes, count: width * height * 4))
    }
}
