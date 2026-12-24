import FileSecurity
import Foundation
import Observability
import ServiceBridge
import ToolPlan

/// Everything the service does for one file: private copy, content check, conversion, output check.
public struct RequestHandler: Sendable {
    public static let converters: [any Converter] = [
        ImageConverter(), SVGConverter(), PDFImageConverter(), DocumentConverter(), MediaConverter(),
        SoundConverter(), TableConverter(), SubtitleConverter(), PagesConverter(), PDFOfficeConverter(), MatroskaConverter(), AnimationConverter(), ArchiveConverter(),
    ]
    /// Share of the private copy in the reported progress.
    private static let copyShare = 0.1

    private let storage: PrivateStorage
    private let limits: Limits
    private let converters: [any Converter]

    public init(
        storage: PrivateStorage = PrivateStorage(), limits: Limits = Limits(),
        converters: [any Converter] = Self.converters
    ) {
        self.storage = storage
        self.limits = limits
        self.converters = converters
    }

    /// `sources` holds the first file and those listed in `request.others`.
    public func perform(_ request: ServiceRequest, _ sources: [FileHandle], _ log: EventLog) async throws -> ServiceOutput {
        guard let source = sources.first else { throw CodedError(.serviceProtocolError) }
        return switch request.action {
        case .convert: try await handle(request, source, log)
        case .preview, .pages: try await preview(request, source, log)
        case .tool: try await apply(request, sources, log)
        }
    }

    private func apply(_ request: ServiceRequest, _ sources: [FileHandle], _ log: EventLog) async throws -> ServiceOutput {
        guard let plan = request.plan else { throw CodedError(.serviceProtocolError) }
        let formats = [request.declared] + request.others
        guard formats.count == sources.count, formats.allSatisfy({ ToolCatalog.accepts(plan, $0) }),
              ToolCatalog.counts(for: plan.tool).contains(formats.count) || !plan.joinsFiles && formats.count == 1,
              request.output == ToolCatalog.output(for: plan.tool, from: request.declared)
        else { throw CodedError(.conversionUnsupported) }
        let report = ServiceProgress.report
        let component = Self.component(for: plan.tool, request.declared)

        return try await storage.withFolder { folder in
            // One step for all files, so that a large collage does not flood the log.
            let copies = try await log.span(.inputSnapshot, .intake) {
                try zip(sources, formats).enumerated().map { index, source in
                    let own = folder.appending(path: "source-\(index)")
                    do {
                        try FileManager.default.createDirectory(
                            at: own, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    } catch { throw CodedError(.tempFolderFailed) }
                    let copy = try PrivateStorage.snapshot(
                        source.0, into: own, format: source.1, maximumBytes: limits.inputBytes(for: source.1))
                    report(Self.copyShare * Double(index + 1) / Double(sources.count))
                    return (url: copy.url, handle: copy.handle, format: source.1)
                }
            }
            try await log.span(.inputValidate, .validation) {
                for copy in copies { try TypeValidation.validate(copy.handle, declared: copy.format, limits: limits) }
            }
            try Task.checkCancellation()
            let job = ToolJob(
                plan: plan, inputs: copies.map { .init(url: $0.url, format: $0.format) }, output: request.output, folder: folder,
                limits: limits, password: request.password) { report(Self.copyShare + $0 * (1 - Self.copyShare)) }
            return try await finish(job, component, log)
        }
    }

    private func finish(_ job: ToolJob, _ component: LogComponent, _ log: EventLog) async throws -> ServiceOutput {
        switch job.plan {
        case .readMetadata, .readQR, .inspectMedia:
            return try await log.span(.toolApply, component) {
                let found = switch job.plan {
                case .readQR: try MetadataTools.readCodes(job)
                case .inspectMedia: try await MediaTools.inspect(job)
                default: component == .media ? try await MediaMetadata.read(job) : try MetadataTools.read(job)
                }
                let url = job.folder.appending(path: "report")
                do {
                    try JSONEncoder().encode(found).write(to: url)
                    return ServiceOutput(handle: try FileHandle(forReadingFrom: url), notices: [])
                } catch { throw CodedError(.tempFolderFailed) }
            }
        case .extractArchive:
            return try await log.span(.toolApply, component) {
                let result = try ArchiveTools.extract(job)
                return ServiceOutput(handle: try FileAccess.open(result.url, maximumBytes: .max).handle, parts: result.parts,
                    notices: result.skipped > 0 ? [.linksDropped(result.skipped)] : [])
            }
        default:
            let conversion = try await log.span(.toolApply, component) {
                switch job.plan {
                case .writeMetadata(let change) where component == .media: try await MediaMetadata.write(job, change)
                case _ where component == .media: try await MediaTools.apply(job)
                case .writeMetadata(let change): try await MetadataTools.write(job, change)
                case .merge, .split, .organize: try PDFTools.apply(job)
                case .compress where job.output == .pdf: try PDFTools.apply(job)
                default: try await ImageTools.apply(job)
                }
            }
            try Task.checkCancellation()
            return try await log.span(.outputVerify, .serviceOutput) {
                switch job.plan {
                case .writeMetadata(let change) where component == .media: try await MediaMetadata.verify(conversion, for: job, change)
                case _ where component == .media: try await MediaTools.verify(conversion, for: job)
                case .writeMetadata(let change): try MetadataTools.verify(conversion, for: job, change)
                case .merge, .split, .organize: try PDFTools.verify(conversion, for: job)
                case .compress where job.output == .pdf: try PDFTools.verify(conversion, for: job)
                default: try ImageTools.verify(conversion, for: job)
                }
                return try join(conversion, in: job.folder)
            }
        }
    }

    private static func component(for tool: Tool, _ format: FileFormat) -> LogComponent {
        switch tool {
        case _ where ToolCatalog.media.contains(format): .media
        case .extractArchive: .archive
        case .merge, .split, .organize: .pdf
        default: format == .pdf ? .pdf : .image
        }
    }

    public func handle(_ request: ServiceRequest, _ source: FileHandle, _ log: EventLog) async throws -> ServiceOutput {
        guard FormatCatalog.outputs(for: request.declared).contains(request.output),
              let converter = converters.first(where: { $0.supports(request.declared, to: request.output) })
        else { throw CodedError(.conversionUnsupported) }
        let report = ServiceProgress.report

        return try await storage.withFolder { folder in
            let snapshot = try await log.span(.inputSnapshot, .intake) {
                try PrivateStorage.snapshot(
                    source, into: folder, format: request.declared,
                    maximumBytes: limits.inputBytes(for: request.declared)) { report($0 * Self.copyShare) }
            }
            try await log.span(.inputValidate, .validation) {
                try TypeValidation.validate(snapshot.handle, declared: request.declared, limits: limits)
            }
            try Task.checkCancellation()
            let job = ConversionJob(
                input: snapshot.url, inputFormat: request.declared, output: request.output, folder: folder,
                limits: limits, password: request.password, quality: request.quality) { report(Self.copyShare + $0 * (1 - Self.copyShare)) }
            let conversion = try await log.span(.convert, converter.component) { try await converter.convert(job) }
            try Task.checkCancellation()
            return try await log.span(.outputVerify, .serviceOutput) {
                try await converter.verify(conversion, for: job)
                return try join(conversion, in: folder)
            }
        }
    }

    /// Draws a small picture. The app shows the pixels without parsing any file format.
    public func preview(_ request: ServiceRequest, _ source: FileHandle, _ log: EventLog) async throws -> ServiceOutput {
        guard let component = PreviewRenderer.component(for: request.declared) else { throw CodedError(.previewUnavailable) }
        guard request.action == .preview || request.declared == .pdf else { throw CodedError(.previewUnavailable) }
        let maximumBytes = limits.previewBytes(for: request.declared)
        let report = ServiceProgress.report
        return try await storage.withFolder { folder in
            let snapshot = try await log.span(.inputSnapshot, .intake) {
                try PrivateStorage.snapshot(
                    source, into: folder, format: request.declared, maximumBytes: maximumBytes) { report($0 * 0.9) }
            }
            try await log.span(.inputValidate, .validation) {
                try TypeValidation.validate(snapshot.handle, declared: request.declared, limits: limits)
            }
            let job = ConversionJob(
                input: snapshot.url, inputFormat: request.declared, output: .pdf, folder: folder, limits: limits,
                password: request.password) { report(0.9 + $0 * 0.1) }
            return try await log.span(.previewRender, component) {
                let pictures = request.action == .pages
                    ? try PreviewRenderer.pages(job) : [try await PreviewRenderer.render(job)]
                let file = folder.appending(path: "preview")
                do {
                    try pictures.reduce(into: Data()) { $0 += $1 }.write(to: file)
                    return ServiceOutput(
                        handle: try FileHandle(forReadingFrom: file),
                        parts: request.action == .pages ? pictures.map { Int64($0.count) } : [], notices: [])
                } catch { throw CodedError(.tempFolderFailed) }
            }
        }
    }

    /// The descriptor stays valid after the folder is deleted.
    private func join(_ conversion: Conversion, in folder: URL) throws -> ServiceOutput {
        let files = try conversion.outputs.map { try FileAccess.open($0, maximumBytes: .max) }
        guard let first = files.first else { throw CodedError(.outputInvalid) }
        guard files.count > 1 else { return ServiceOutput(handle: first.handle, notices: conversion.notices) }
        let joined = folder.appending(path: "joined")
        guard FileManager.default.createFile(atPath: joined.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CodedError(.tempFolderFailed) }
        let target: FileHandle
        do { target = try FileHandle(forUpdating: joined) } catch { throw CodedError(.tempFolderFailed) }
        for file in files { try FileAccess.append(file, to: target) }
        return ServiceOutput(handle: target, parts: files.map(\.byteCount), notices: conversion.notices)
    }
}
