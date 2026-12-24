import FileSecurity
import Foundation
import Observability

/// Implemented by the XPC client in the app and by fakes in tests.
public protocol PreviewService: Sendable {
    /// Returns an encoded `RawPicture`.
    func preview(_ source: FileHandle, format: FileFormat, password: String?) async throws -> FileHandle
    /// Returns one encoded `RawPicture` per page.
    func pages(_ source: FileHandle, password: String?) async throws -> (handle: FileHandle, parts: [Int64])
}

public struct PreviewFile: Sendable {
    private let service: any PreviewService
    private let log: EventLog
    private let limits: Limits

    public init(service: any PreviewService, log: EventLog, limits: Limits = Limits()) {
        self.service = service
        self.log = log
        self.limits = limits
    }

    @concurrent
    public func load(_ url: URL, password: String? = nil, trace: TraceContext = .root()) async -> Result<RawPicture, CodedError> {
        await run(url, trace) { file, format in
            let answer = try await service.preview(file, format: format, password: password)
            return try RawPicture(reading: answer, maximumSide: limits.previewSide)
        }
    }

    /// All pages of a PDF, very small.
    @concurrent
    public func pages(_ url: URL, password: String? = nil, trace: TraceContext = .root()) async -> Result<[RawPicture], CodedError> {
        await run(url, trace) { file, _ in
            let answer = try await service.pages(file, password: password)
            guard (1...limits.pdfPages).contains(answer.parts.count) else { throw CodedError(.serviceProtocolError) }
            return try RawPicture.list(reading: answer.handle, parts: answer.parts, maximumSide: limits.previewSide)
        }
    }

    private func run<Value: Sendable>(
        _ url: URL, _ trace: TraceContext, _ body: (FileHandle, FileFormat) async throws -> Value
    ) async -> Result<Value, CodedError> {
        await TraceContext.$current.withValue(trace) {
            let format = FileFormat(fileExtension: url.pathExtension)
            guard let job = JobID(1) else { return .failure(CodedError(.internalError)) }
            var value: Value?
            let (result, _) = await JobRunner(log: log).run(.preview, job: job, inputFormat: format) {
                guard let format else { throw CodedError(.previewUnavailable) }
                let opened = try await log.span(.inputOpen, .fileAccess) {
                    try FileAccess.open(url, as: format, maximumBytes: limits.previewBytes(for: format))
                }
                value = try await log.span(.serviceRequest, .serviceClient) { try await body(opened.handle, format) }
                return JobSummary(inputBytes: opened.byteCount)
            }
            if let value { return .success(value) }
            if case .failed(let code) = result { return .failure(CodedError(code)) }
            return .failure(CodedError(.previewUnavailable))
        }
    }
}
