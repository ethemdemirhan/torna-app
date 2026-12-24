import CoreGraphics
import FileSecurity
import Foundation
import Observability
import WebPEncoder

/// The only place that calls the libraries in Engines. They receive decoded pixels or samples, never a file.
enum WebP {
    static let maximumSide = 16_383

    static func encode(_ image: CGImage, quality: Double) throws -> Data {
        let (width, height) = (image.width, image.height)
        guard max(width, height) <= maximumSide else { throw CodedError(.outputTooLarge) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CodedError(.conversionFailed) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data else { throw CodedError(.conversionFailed) }
        let pixels = bytes.bindMemory(to: UInt8.self, capacity: width * height * 4)
        // CoreGraphics stores colours multiplied by their opacity, WebP does not.
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = Int(pixels[index + 3])
            guard alpha > 0, alpha < 255 else { continue }
            for channel in index..<index + 3 { pixels[channel] = UInt8(min(255, (Int(pixels[channel]) * 255 + alpha / 2) / alpha)) }
        }
        try Task.checkCancellation()
        var output: UnsafeMutablePointer<UInt8>?
        let count = WebPEncodeRGBA(
            pixels, Int32(width), Int32(height), Int32(width * 4), Float(min(max(quality, 0), 1) * 100), &output)
        guard count > 0, let output else { throw CodedError(.conversionFailed) }
        defer { WebPFree(output) }
        return Data(bytes: output, count: count)
    }
}
