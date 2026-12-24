import FileSecurity
import Foundation
import Observability
import PDFKit
import ToolPlan

/// Tools that rearrange pages. Page content is copied as it is and not drawn again.
enum PDFTools {
    static func apply(_ job: ToolJob) throws -> Conversion {
        switch job.plan {
        case .merge: try merge(job)
        case .split(let rule): try split(job, rule)
        case .organize(let pages): try organize(job, pages)
        case .compress(let compression): try compress(job, compression)
        default: throw CodedError(.conversionUnsupported)
        }
    }

    static func verify(_ conversion: Conversion, for job: ToolJob) throws {
        guard !conversion.outputs.isEmpty else { throw CodedError(.outputInvalid) }
        var pages = 0
        for output in conversion.outputs {
            guard let document = PDFDocument(url: output), !document.isEncrypted, document.pageCount > 0
            else { throw CodedError(.outputInvalid) }
            pages += document.pageCount
        }
        let expected: Int? = switch job.plan {
        case .organize(let pages): pages.count
        case .merge, .compress, .split(.every): try job.inputs.reduce(0) { $0 + (try open($1, job)).pageCount }
        default: nil
        }
        guard expected == nil || expected == pages else { throw CodedError(.outputInvalid) }
    }

    private static func open(_ input: ToolJob.Input, _ job: ToolJob) throws -> PDFDocument {
        let document = try PDFSource.open(input.url, limits: job.limits, readsText: false, password: job.password)
        // The author may allow reading only. The owner password lifts this.
        guard document.allowsDocumentAssembly || document.allowsDocumentChanges else { throw CodedError(.inputProtected) }
        return document
    }

    private static func notices(_ documents: [PDFDocument]) -> [ConversionNotice] {
        var notices: [ConversionNotice] = []
        if documents.contains(where: \.isEncrypted) { notices.append(.passwordRemoved) }
        if documents.contains(where: { ($0.outlineRoot?.numberOfChildren ?? 0) > 0 }) { notices.append(.bookmarksDropped) }
        return notices
    }

    /// `pages` counts from 0. A page may appear more than once, so each one is copied.
    private static func write(_ pages: [(source: PDFDocument, index: Int, turns: Int)], to url: URL) throws {
        let result = PDFDocument()
        for (position, item) in pages.enumerated() {
            try Task.checkCancellation()
            guard let page = item.source.page(at: item.index)?.copy() as? PDFPage else { throw CodedError(.inputDamaged) }
            page.rotation = (page.rotation + item.turns * 90) % 360
            result.insert(page, at: position)
        }
        guard result.write(to: url) else { throw CodedError(.conversionFailed) }
    }

    private static func merge(_ job: ToolJob) throws -> Conversion {
        let documents = try job.inputs.map { try open($0, job) }
        let pages = documents.flatMap { document in (0..<document.pageCount).map { (source: document, index: $0, turns: 0) } }
        guard pages.count <= job.limits.pdfPages else { throw CodedError(.inputTooManyPages) }
        try write(pages, to: job.outputURL())
        return Conversion(outputs: [job.outputURL()], notices: notices(documents))
    }

    private static func split(_ job: ToolJob, _ rule: PDFSplit) throws -> Conversion {
        let document = try open(try job.first(), job)
        let ranges: [ClosedRange<Int>] = switch rule {
        case .every(let size): stride(from: 1, through: document.pageCount, by: size).map { $0...min($0 + size - 1, document.pageCount) }
        case .ranges(let ranges): ranges
        }
        guard ranges.allSatisfy({ $0.upperBound <= document.pageCount }) else { throw CodedError(.pageOutOfRange) }
        var outputs: [URL] = []
        for (index, range) in ranges.enumerated() {
            try autoreleasepool {
                try write(range.map { (source: document, index: $0 - 1, turns: 0) }, to: job.outputURL(index + 1))
            }
            outputs.append(job.outputURL(index + 1))
            job.progress(Double(index + 1) / Double(ranges.count))
        }
        return Conversion(outputs: outputs, notices: notices([document]))
    }

    private static func organize(_ job: ToolJob, _ pages: [PagePlan]) throws -> Conversion {
        let document = try open(try job.first(), job)
        guard pages.allSatisfy({ $0.number <= document.pageCount }) else { throw CodedError(.pageOutOfRange) }
        try write(pages.map { (source: document, index: $0.number - 1, turns: $0.quarterTurns) }, to: job.outputURL())
        return Conversion(outputs: [job.outputURL()], notices: notices([document]))
    }

    /// Only pictures get smaller. Text and drawings stay sharp.
    private static func compress(_ job: ToolJob, _ compression: Compression) throws -> Conversion {
        let input = try job.first()
        let document = try open(input, job)
        let pages = PDFDocument()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index)?.copy() as? PDFPage else { throw CodedError(.inputDamaged) }
            pages.insert(page, at: index)
        }
        guard pages.write(to: job.outputURL(), withOptions: [
            .saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true,
        ]) else { throw CodedError(.conversionFailed) }
        let size = try ImageTools.size(job.outputURL())
        guard size < (try ImageTools.size(input.url)) else { throw CodedError(.compressionNoGain) }
        if case .targetBytes(let target) = compression, size > target { throw CodedError(.compressionTargetUnreachable) }
        return Conversion(outputs: [job.outputURL()], notices: notices([document]))
    }
}
