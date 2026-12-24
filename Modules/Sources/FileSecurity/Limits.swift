import Observability

/// Every upper bound in one place. Starting values from docs/threat-model.md.
public struct Limits: Sendable {
    public var filesPerOperation = 500
    public var imageBytes: Int64 = 1_000_000_000
    public var imagePixels = 200_000_000
    public var serviceMemoryBytes: UInt64 = 4_000_000_000
    public var pdfBytes: Int64 = 1_000_000_000
    public var documentBytes: Int64 = 200_000_000
    public var textBytes: Int64 = 50_000_000
    public var mediaBytes: Int64 = 50_000_000_000
    /// Time without any progress, not the total time.
    public var serviceSeconds: Double = 60
    /// Text is read in one step without progress. 5 MB of Markdown took 6 seconds, and the very first
    /// text recognition took 52 seconds, because the system prepares its model.
    public var documentSeconds: Double = 180
    /// Decoding one frame of a movie. Shorter than `serviceSeconds`, so a damaged movie does not end the service.
    public var frameSeconds: Double = 15
    public var pdfPages = 2_000
    public var mediaSeconds: Double = 6 * 3_600
    /// 8K. Every frame needs memory for all of its pixels, several times.
    public var videoPixels = 8_192 * 4_320
    public var archiveEntries = 10_000
    /// Including the empty ones in between.
    public var tableCells = 5_000_000
    public var archiveBytes: Int64 = 1_000_000_000
    /// Applies to entries above 10 MB. Small, repetitive XML often compresses better than this.
    public var archiveRatio: Int64 = 100
    public var archivePartBytes: Int64 = 100_000_000
    /// Joining a hundred large files, or unpacking a large archive.
    public var toolSeconds = 900.0
    /// Archives that are unpacked for the user, not documents inside an archive.
    public var archiveFileBytes: Int64 = 4_000_000_000
    public var extractedBytes: Int64 = 20_000_000_000
    public var folderEntries = 50_000

    /// Longer side of a preview.
    public var previewSide = 1_024
    /// Folders that one action may open in Terminal.
    public var terminalFolders = 10

    private static let documents: Set<FileFormat> = [
        .txt, .md, .docx, .xlsx, .xls, .ods, .csv, .tsv, .srt, .vtt, .rtf, .rtfd, .html, .epub, .pptx, .ppt,
    ]

    public init() {}

    /// Lower than for a conversion, because a preview should appear quickly.
    public func previewBytes(for format: FileFormat) -> Int64 {
        switch format {
        case .txt, .md, .svg, .csv, .tsv, .srt, .vtt, .html: 2_000_000
        case .docx, .xlsx, .xls, .ods, .rtf, .rtfd, .epub, .pages, .pptx, .ppt: 20_000_000
        case .mov, .mp4, .mkv, .webm, .avi: 2_000_000_000
        default: min(inputBytes(for: format), 500_000_000)
        }
    }

    /// Uncompressed results are far larger than their sources, for example BMP pages of a PDF.
    public func outputBytes(for format: FileFormat) -> Int64 { max(inputBytes(for: format), 20_000_000_000) }

    public func seconds(for input: FileFormat, to output: FileFormat) -> Double {
        Self.documents.contains(input) || Self.documents.contains(output) ? documentSeconds : serviceSeconds
    }

    public func inputBytes(for format: FileFormat) -> Int64 {
        switch format {
        case .jpg, .png, .heic, .tiff, .bmp, .webp, .avif, .gif: imageBytes
        case .pdf: pdfBytes
        case .docx, .xlsx, .xls, .ods, .rtf, .rtfd, .epub, .pages, .pptx, .ppt: documentBytes
        case .txt, .md, .svg, .csv, .tsv, .srt, .vtt, .html: textBytes
        case .mov, .mp4, .mkv, .webm, .avi, .wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus: mediaBytes
        case .zip, .tar, .gz: archiveFileBytes
        }
    }
}
