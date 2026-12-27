import Observability

/// Which output formats exist for which input. The wheel offers these pairs and the service
/// checks every request against the same table. The input format itself is never offered.
public enum FormatCatalog {
    private static let groups: [(inputs: [FileFormat], outputs: [FileFormat])] = [
        ([.jpg, .png, .heic, .tiff, .bmp, .webp, .avif], [.jpg, .png, .heic, .tiff, .bmp, .webp, .avif, .pdf]),
        ([.gif], [.jpg, .png, .webp, .pdf, .mp4, .mov]),
        ([.svg], [.jpg, .png, .heic, .tiff, .webp, .avif, .pdf]),
        ([.pdf], [.png, .jpg, .txt, .docx, .md, .xlsx, .pptx, .epub]),
        ([.docx, .rtf, .rtfd, .html, .epub, .txt, .md], [.pdf, .docx, .txt, .md, .rtf, .html, .epub]),
        ([.pptx, .ppt], [.pdf, .docx, .txt, .md]),
        ([.pages], [.pdf, .jpg, .png]),
        ([.mov, .mp4, .mkv, .webm, .avi], [.mov, .mp4, .mkv, .gif, .m4a, .mp3]),
        ([.wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus], [.wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus]),
        ([.xlsx, .xls, .ods, .csv, .tsv], [.xlsx, .ods, .csv, .tsv, .pdf]),
        ([.zip, .tar, .gz], [.zip, .tar, .gz]),
        ([.srt, .vtt], [.srt, .vtt]),
    ]

    /// Formats that lose detail to become small, with the quality that is used when the user chose none.
    public static let qualities: [FileFormat: Double] = [
        .jpg: 0.9, .heic: 0.9, .webp: 0.9, .avif: 0.9, .mp3: 0.8, .ogg: 0.8, .opus: 0.8,
    ]

    public static func outputs(for input: FileFormat) -> [FileFormat] {
        groups.first { $0.inputs.contains(input) }?.outputs.filter { $0 != input } ?? []
    }

    /// Scanned pages are recognized as text for these pairs. The first time, macOS prepares its model, which takes a minute or more.
    public static func recognizesText(from input: FileFormat?, to output: FileFormat) -> Bool {
        input == .pdf && [.txt, .md, .docx, .epub, .xlsx].contains(output)
    }

    /// Formats that every selected file can be converted to.
    public static func outputs(for inputs: [FileFormat?]) -> [FileFormat] {
        guard let first = inputs.first, let first else { return [] }
        return outputs(for: first).filter { output in
            inputs.allSatisfy { input in input.map { outputs(for: $0).contains(output) } ?? false }
        }
    }

    /// Formats that at least one file can be converted to, in a stable order.
    public static func anyOutputs(for inputs: some Sequence<FileFormat>) -> [FileFormat] {
        let inputs = Set(inputs)
        var result: [FileFormat] = []
        for input in FileFormat.allCases where inputs.contains(input) {
            for output in outputs(for: input) where !result.contains(output) { result.append(output) }
        }
        return result
    }
}
