import FileSecurity
import Foundation
import Observability
import PDFKit

/// Text documents. Every reader produces the same model and every writer takes it.
public struct DocumentConverter: Converter {
    public var component: LogComponent { .document }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        let inputs: Set<FileFormat> = [.txt, .md, .docx, .pdf, .rtf, .rtfd, .html, .epub, .pptx, .ppt]
        let outputs: Set<FileFormat> = [.txt, .md, .docx, .pdf, .rtf, .html, .epub]
        return inputs.contains(input) && outputs.contains(output) && FormatCatalog.outputs(for: input).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let document = try Self.read(job)
        guard document.hasText else { throw CodedError(.inputNoText) }
        let output = job.outputURL()
        switch job.output {
        case .pdf: try PDFWriter.write(document, to: output, progress: job.progress)
        case .docx: try save(DocxWriter.write(document), to: output)
        case .rtf: try save(RTFWriter.write(document), to: output)
        case .html: try save(Data(HTMLWriter.write(document).utf8), to: output)
        case .epub: try save(EpubFile.write(document), to: output)
        case .md: try save(Data(Markdown.write(document).utf8), to: output)
        default: try save(Data(PlainText.write(document).utf8), to: output)
        }
        return Conversion(outputs: [output], notices: document.notices)
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        let isValid: Bool
        do {
            switch job.output {
            case .pdf:
                let document = PDFDocument(url: output)
                isValid = (0..<(document?.pageCount ?? 0)).contains { document?.page(at: $0)?.numberOfCharacters ?? 0 > 0 }
            case .docx, .epub:
                var limits = job.limits
                // Our own output may hold more than an untrusted file is allowed to.
                limits.archivePartBytes = .max
                limits.archiveBytes = .max
                limits.archiveRatio = 2_000
                isValid = try (job.output == .docx ? DocxReader.read(output, limits: limits) : EpubFile.read(output, limits: limits)).hasText
            case .rtf: isValid = try RTFReader.read(output).hasText
            case .html: isValid = try HTMLReader.read(output).hasText
            default: isValid = try !PlainText.load(output).allSatisfy(\.isWhitespace)
            }
        } catch is CancellationError { throw CancellationError() } catch { throw CodedError(.outputInvalid) }
        guard isValid else { throw CodedError(.outputInvalid) }
    }

    static func read(_ job: ConversionJob) throws -> Document {
        switch job.inputFormat {
        case .pdf: try PDFTextReader.read(job)
        case .docx: try DocxReader.read(job.input, limits: job.limits)
        case .md: try Markdown.read(PlainText.load(job.input))
        case .rtf, .rtfd: try RTFReader.read(job.input)
        case .html: try HTMLReader.read(job.input)
        case .epub: try EpubFile.read(job.input, limits: job.limits)
        case .pptx: try PptxReader.read(job.input, limits: job.limits)
        case .ppt: try PptReader.read(job.input, limits: job.limits)
        default: PlainText.read(try PlainText.load(job.input))
        }
    }

    private func save(_ data: Data, to url: URL) throws {
        do { try data.write(to: url) } catch { throw CodedError(.conversionFailed) }
    }
}
