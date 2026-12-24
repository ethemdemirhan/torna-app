import FileSecurity
import Foundation
import Observability

/// Everything about one request. All files are inside its private folder.
public struct ConversionJob: Sendable {
    public let input: URL
    public let inputFormat: FileFormat
    public let output: FileFormat
    public let folder: URL
    public let limits: Limits
    /// For protected PDF files. Kept in memory only.
    public let password: String?
    /// From 0.05 to 1. Used only by formats that lose detail.
    let quality: Double
    /// From 0 to 1.
    public let progress: @Sendable (Double) -> Void

    public init(
        input: URL, inputFormat: FileFormat, output: FileFormat, folder: URL, limits: Limits = Limits(),
        password: String? = nil, quality: Double? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.input = input
        self.inputFormat = inputFormat
        self.output = output
        self.folder = folder
        self.limits = limits
        self.password = password
        self.quality = Image.quality(quality ?? FormatCatalog.qualities[output] ?? 1, for: output)
        self.progress = progress
    }

    func outputURL(_ number: Int = 1) -> URL { folder.appending(path: "output-\(number).\(output.rawValue)") }
}

public struct Conversion: Sendable {
    /// More than one only for the pages of a PDF.
    public var outputs: [URL]
    public var notices: [ConversionNotice] = []
}

public protocol Converter: Sendable {
    var component: LogComponent { get }
    func supports(_ input: FileFormat, to output: FileFormat) -> Bool
    func convert(_ job: ConversionJob) async throws -> Conversion
    /// Reopens the outputs and throws `OUTPUT_INVALID` when they are not what was promised.
    func verify(_ conversion: Conversion, for job: ConversionJob) async throws
}
