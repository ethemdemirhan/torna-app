import AppKit
import Core
import FileSecurity
import Localization
import Observability
import SwiftUI

/// Shows pixels that the service has drawn. No file format is read in this process.
struct PreviewView: View {
    let file: URL
    let loader: PreviewFile
    let text: Translator
    @State private var result: Result<RawPicture, CodedError>?

    var body: some View {
        Group {
            switch result {
            case nil: ProgressView().controlSize(.small)
            case .success(let picture):
                if let image = picture.image {
                    Image(decorative: image, scale: 2).resizable().scaledToFit()
                        .accessibilityLabel(Text(verbatim: "\(text(.filePreview)): \(file.lastPathComponent)"))
                }
            case .failure(let error):
                Text(verbatim: text.explanation(error.code)).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 360, height: 360)
        .task { result = await loader.load(file) }
    }
}

extension RawPicture {
    /// The size was checked when the pixels were read.
    var image: CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
