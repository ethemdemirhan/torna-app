import FileSecurity
import Foundation
import Observability
import PDFKit

/// Spreadsheets. Every reader produces the same model and every writer takes it.
public struct TableConverter: Converter {
    static let formats: Set<FileFormat> = [.xlsx, .xls, .ods, .csv, .tsv]
    public var component: LogComponent { .document }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        Self.formats.contains(input) && FormatCatalog.outputs(for: input).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        var book = try Self.read(job.input, job.inputFormat, job.limits)
        guard book.sheets.contains(where: { !$0.isEmpty }) else { throw CodedError(.inputNoText) }
        let isText = [.csv, .tsv].contains(job.inputFormat)
        var outputs = [job.outputURL()]
        switch job.output {
        case .csv, .tsv:
            // These formats hold one table, so every sheet gets its own file.
            let sheets = book.sheets.filter { !$0.isEmpty }
            outputs = []
            for (index, sheet) in sheets.enumerated() {
                try Task.checkCancellation()
                let (data, hasGuarded) = CSVFile.write(sheet, job.output, guards: !isText)
                if hasGuarded, !book.notices.contains(.formulasGuarded) { book.notices.append(.formulasGuarded) }
                outputs.append(job.outputURL(index + 1))
                try Self.save(data, to: job.outputURL(index + 1))
                job.progress(Double(index + 1) / Double(sheets.count))
            }
        case .pdf: try TablePDF.write(book, to: outputs[0], progress: job.progress)
        default:
            if isText { for index in book.sheets.indices { book.sheets[index].rows = book.sheets[index].rows.map { $0.map(\.recognized) } } }
            try Self.save(try job.output == .ods ? OdsFile.write(book) : XlsxFile.write(book), to: outputs[0])
        }
        return Conversion(outputs: outputs, notices: book.notices)
    }

    /// Reads the result again. Not one filled cell may be missing.
    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        do {
            if job.output == .pdf {
                let document = conversion.outputs.first.flatMap(PDFDocument.init(url:))
                guard (0..<(document?.pageCount ?? 0)).contains(where: { document?.page(at: $0)?.numberOfCharacters ?? 0 > 0 })
                else { throw CodedError(.outputInvalid) }
                return
            }
            var limits = job.limits
            // Our own output may hold more than an untrusted file is allowed to.
            (limits.archivePartBytes, limits.archiveBytes, limits.archiveRatio, limits.tableCells) = (.max, .max, 2_000, .max)
            let expected = try Self.read(job.input, job.inputFormat, job.limits).sheets.map(\.filledCells).filter { $0 > 0 }
            let result = try conversion.outputs.flatMap { try Self.read($0, job.output, limits).sheets.map(\.filledCells) }.filter { $0 > 0 }
            guard result == expected else { throw CodedError(.outputInvalid) }
        } catch is CancellationError { throw CancellationError() } catch { throw CodedError(.outputInvalid) }
    }

    static func read(_ url: URL, _ format: FileFormat, _ limits: Limits) throws -> Workbook {
        switch format {
        case .xlsx: try XlsxFile.read(url, limits: limits)
        case .ods: try OdsFile.read(url, limits: limits)
        case .xls: try XlsReader.read(url, limits: limits)
        default: try CSVFile.read(url, format, limits: limits)
        }
    }

    /// The beginning of the first table that holds anything.
    static func preview(_ job: ConversionJob) throws {
        let book = try read(job.input, job.inputFormat, job.limits)
        guard var sheet = book.sheets.first(where: { !$0.isEmpty }) else { throw CodedError(.inputNoText) }
        sheet.rows = sheet.rows.prefix(60).map { Array($0.prefix(12)) }
        guard !sheet.isEmpty else { throw CodedError(.previewUnavailable) }
        try TablePDF.write(Workbook(sheets: [sheet]), to: job.outputURL()) { _ in }
    }

    static func save(_ data: Data, to url: URL) throws {
        do { try data.write(to: url) } catch { throw CodedError(.conversionFailed) }
    }
}
