import AVFoundation
import CoreGraphics
import Foundation
import Observability
import ToolPlan

/// Shows a sound as a picture.
enum Waveform {
    /// Enough to see where somebody speaks, and quick to decode. Not lower, because of `MediaRender.steepest`.
    private static let rate = 16_000.0

    /// The loudest sample of each of `count` equal parts.
    static func peaks(
        _ asset: AVAsset, _ track: AVAssetTrack, seconds: Double, count: Int, progress: @Sendable (Double) -> Void
    ) throws -> [Float] {
        var peaks = [Float](repeating: 0, count: count)
        let perPart = max(1, seconds * rate / Double(count))
        var frame = 0.0
        try MediaRender.read(asset, track, rate: rate, channels: 1, seconds: seconds, progress: progress) { samples in
            for sample in samples {
                let part = min(count - 1, Int(frame / perPart))
                peaks[part] = max(peaks[part], abs(sample))
                frame += 1
            }
        }
        return peaks
    }

    static func peaks(_ file: SoundFile, count: Int, progress: @Sendable (Double) -> Void) throws -> [Float] {
        var peaks = [Float](repeating: 0, count: count)
        let perPart = max(1, file.seconds * file.rate / Double(count))
        var frame = 0
        try file.read(progress: progress) { buffer in
            guard let samples = buffer.floatChannelData else { throw CodedError(.conversionFailed) }
            for channel in 0..<min(2, file.channels) {
                for index in 0..<Int(buffer.frameLength) {
                    let part = min(count - 1, Int(Double(frame + index) / perPart))
                    peaks[part] = max(peaks[part], abs(samples[channel][index]))
                }
            }
            frame += Int(buffer.frameLength)
        }
        return peaks
    }

    /// Without `background` everything around the wave is transparent.
    static func draw(_ peaks: [Float], width: Int, height: Int, wave: PlanColor, background: PlanColor?) throws -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CodedError(.conversionFailed) }
        func color(_ color: PlanColor) -> CGColor { CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1) }
        if let background {
            context.setFillColor(color(background))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        context.setFillColor(color(wave))
        let step = Double(width) / Double(max(peaks.count, 1))
        // Quiet recordings are drawn as large as loud ones.
        let highest = Double(max(peaks.max() ?? 0, 0.01))
        for (index, peak) in peaks.enumerated() {
            let bar = max(2, Double(peak) / highest * Double(height) * 0.8)
            context.fill(CGRect(x: Double(index) * step, y: (Double(height) - bar) / 2, width: max(1, step * 0.7), height: bar))
        }
        guard let image = context.makeImage() else { throw CodedError(.conversionFailed) }
        return image
    }
}
