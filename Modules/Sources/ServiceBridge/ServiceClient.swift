import Foundation
import Observability
import os
import ToolPlan

private struct Reply: Sendable {
    let data: Data
    let output: FileHandle?
}

/// Resumes a continuation once, whichever of reply, crash, timeout or cancellation comes first.
private final class OneShot<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var early: Result<Value, any Error>?
        var isDone = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func attach(_ continuation: CheckedContinuation<Value, any Error>) {
        let early = state.withLock { state -> Result<Value, any Error>? in
            if state.early == nil { state.continuation = continuation }
            return state.early
        }
        if let early { continuation.resume(with: early) }
    }

    func finish(_ result: Result<Value, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            guard !state.isDone else { return nil }
            state.isDone = true
            if state.continuation == nil { state.early = result }
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }
}

/// App side of the XPC border. Uses one connection per request.
public final class ServiceClient: Sendable {
    private static let maximumAttempts = 5
    private let makeConnection: @Sendable () -> NSXPCConnection
    private let requirement: String?
    private let timeout: Duration
    private let log: EventLog

    /// `requirement` must be nil only in tests, which use an in-process listener.
    public init(
        requirement: String?, timeout: Duration, log: EventLog,
        makeConnection: @escaping @Sendable () -> NSXPCConnection
    ) {
        self.requirement = requirement
        self.timeout = timeout
        self.log = log
        self.makeConnection = makeConnection
    }

    /// The service exits when it was idle for a while, so a new request can reach a process
    /// that is already exiting. Such a request was never started and is safe to send again.
    public func perform(
        _ action: ServiceAction, on source: FileHandle, declared: FileFormat, output: FileFormat, password: String? = nil, quality: Double? = nil,
        timeout: Duration? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ServiceOutput {
        try await perform(on: [source], timeout: timeout, progress: progress) {
            ServiceRequest(action: action, declared: declared, output: output, password: password, quality: quality, trace: $0)
        }
    }

    /// Applies a tool to one file, or joins several files into one result.
    public func perform(
        _ plan: ToolPlan, on sources: [(handle: FileHandle, format: FileFormat)], output: FileFormat, password: String? = nil,
        timeout: Duration? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ServiceOutput {
        guard let first = sources.first else { throw CodedError(.internalError) }
        return try await perform(on: sources.map(\.handle), timeout: timeout, progress: progress) {
            ServiceRequest(
                action: .tool, declared: first.format, output: output, others: sources.dropFirst().map(\.format), plan: plan,
                password: password, trace: $0)
        }
    }

    private func perform(
        on sources: [FileHandle], timeout: Duration?, progress: @escaping @Sendable (Double) -> Void,
        _ makeRequest: (TraceContext) -> ServiceRequest
    ) async throws -> ServiceOutput {
        var attempt = 1
        while true {
            let trace = TraceContext.current ?? .root()
            let gate = ServiceEventGate(trace: trace, log: log, onProgress: progress)
            do {
                return try await send(makeRequest(trace), sources, timeout: timeout ?? self.timeout, gate: gate)
            } catch let error as CodedError where error.code == .serviceCrashed
                && !gate.wasAccepted && attempt < Self.maximumAttempts {
                try await Task.sleep(for: .milliseconds(20 * attempt))
                attempt += 1
            }
        }
    }

    private func send(
        _ request: ServiceRequest, _ sources: [FileHandle], timeout: Duration, gate: ServiceEventGate
    ) async throws -> ServiceOutput {
        try Task.checkCancellation()
        let message = try Wire.encode(request)
        let reply = OneShot<Reply>()

        let connection = makeConnection()
        if let requirement { connection.setCodeSigningRequirement(requirement) }
        connection.remoteObjectInterface = Wire.serviceInterface()
        connection.exportedInterface = NSXPCInterface(with: ServiceEventReceiverXPC.self)
        connection.exportedObject = gate
        let stopped: @Sendable () -> Void = { reply.finish(.failure(CodedError(.serviceCrashed))) }
        connection.interruptionHandler = stopped
        connection.invalidationHandler = stopped
        connection.resume()
        // Closing the connection cancels the request. A parser that does not stop is ended with its process.
        defer { connection.invalidate() }

        let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in stopped() }
        guard let service = proxy as? any ConversionServiceXPC else { throw CodedError(.serviceProtocolError) }
        service.perform(message, sources: sources) { reply.finish(.success(Reply(data: $0, output: $1))) }

        let timer = Task {
            // Every step forward starts the time limit again.
            while case let deadline = gate.lastActivity + timeout, deadline > .now {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
            reply.finish(.failure(CodedError(.serviceTimeout)))
        }
        defer { timer.cancel() }

        let answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply.attach($0) }
        } onCancel: {
            reply.finish(.failure(CancellationError()))
        }
        let response = try Wire.response(answer.data)
        await gate.waitForEvents(response.eventCount)
        if response.wasCancelled { throw CancellationError() }
        if let code = response.errorCode { throw CodedError(code) }
        guard let handle = answer.output else { throw CodedError(.serviceProtocolError) }
        return ServiceOutput(handle: handle, parts: response.parts, notices: response.notices)
    }
}
