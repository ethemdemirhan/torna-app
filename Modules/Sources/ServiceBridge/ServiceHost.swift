import Foundation
import Observability
import os

/// Sends service events to the app, which owns the log file.
private final class ForwardingSink: LogSink {
    private let sent = OSAllocatedUnfairLock(initialState: 0)
    private let receiver: OSAllocatedUnfairLock<(any ServiceEventReceiverXPC)?>

    init(_ receiver: (any ServiceEventReceiverXPC)?) { self.receiver = OSAllocatedUnfairLock(uncheckedState: receiver) }

    func write(_ record: LogRecord) -> Bool {
        let line: Data
        do { line = try record.jsonLine() } catch { return false }
        guard use({ $0.receive(line) }) else { return false }
        sent.withLock { $0 += 1 }
        return true
    }

    var sentCount: Int { sent.withLock { $0 } }

    func accept() { _ = use { $0.accepted() } }
    func progress(_ permille: Int) { _ = use { $0.progress(permille) } }

    private func use(_ body: (any ServiceEventReceiverXPC) -> Void) -> Bool {
        receiver.withLockUnchecked { receiver in
            guard let receiver else { return false }
            body(receiver)
            return true
        }
    }
}

/// Service side of the XPC border.
public final class ServiceHost: NSObject, NSXPCListenerDelegate, Sendable {
    public typealias Handler = @Sendable (ServiceRequest, [FileHandle], EventLog) async throws -> ServiceOutput

    /// macOS delays the restart of a service that exits within about ten seconds of its launch.
    /// Exiting after every request would therefore stall the next file, so the process waits a while.
    public struct ExitPolicy: Sendable {
        public var idle: Duration
        /// How long an abandoned request may keep running before the process is ended.
        public var abandoned: Duration

        public init(idle: Duration = .seconds(15), abandoned: Duration = .seconds(2)) {
            self.idle = idle
            self.abandoned = abandoned
        }
    }

    private let requirement: String?
    private let localSinks: [any LogSink]
    private let policy: ExitPolicy
    private let onExit: @Sendable () -> Void
    private let handler: Handler
    private let connections = OSAllocatedUnfairLock(initialState: (open: 0, accepted: 0))

    /// `onExit` ends the process, and with it anything a hostile file did to its memory.
    public init(
        requirement: String?, localSinks: [any LogSink], policy: ExitPolicy = ExitPolicy(),
        onExit: @escaping @Sendable () -> Void, handler: @escaping Handler
    ) {
        self.requirement = requirement
        self.localSinks = localSinks
        self.policy = policy
        self.onExit = onExit
        self.handler = handler
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let requirement { connection.setCodeSigningRequirement(requirement) }
        connection.exportedInterface = Wire.serviceInterface()
        connection.remoteObjectInterface = NSXPCInterface(with: ServiceEventReceiverXPC.self)
        let sink = ForwardingSink(connection.remoteObjectProxy as? any ServiceEventReceiverXPC)
        let endpoint = Endpoint(
            log: EventLog(sinks: localSinks + [sink]), accept: { sink.accept() },
            progress: { sink.progress($0) },
            sentCount: { sink.sentCount }, handler: handler)
        connection.exportedObject = endpoint
        connections.withLock { $0.open += 1; $0.accepted += 1 }
        connection.invalidationHandler = { [self] in closed(endpoint) }
        connection.resume()
        return true
    }

    private func closed(_ endpoint: Endpoint) {
        endpoint.cancel()
        let accepted = connections.withLock { state in
            state.open -= 1
            return state.accepted
        }
        Task { [self] in
            do {
                try await Task.sleep(for: policy.abandoned)
                // A parser that ignores cancellation can only be stopped together with the process.
                if endpoint.isRunning { return onExit() }
                try await Task.sleep(for: policy.idle)
            } catch { return }
            if connections.withLock({ $0.open == 0 && $0.accepted == accepted }) { onExit() }
        }
    }
}

private final class Endpoint: NSObject, ConversionServiceXPC, Sendable {
    private let log: EventLog
    private let accept: @Sendable () -> Void
    private let progress: @Sendable (Int) -> Void
    private let sentCount: @Sendable () -> Int
    private let handler: ServiceHost.Handler
    private let state = OSAllocatedUnfairLock(initialState: (running: 0, tasks: [Task<Void, Never>]()))

    init(
        log: EventLog, accept: @escaping @Sendable () -> Void,
        progress: @escaping @Sendable (Int) -> Void, sentCount: @escaping @Sendable () -> Int,
        handler: @escaping ServiceHost.Handler
    ) {
        self.log = log
        self.accept = accept
        self.progress = progress
        self.sentCount = sentCount
        self.handler = handler
    }

    var isRunning: Bool { state.withLock { $0.running > 0 } }
    func cancel() { for task in state.withLock({ $0.tasks }) { task.cancel() } }

    func perform(_ request: Data, sources: [FileHandle], reply: @escaping @Sendable (Data, FileHandle?) -> Void) {
        accept()
        state.withLock { $0.running += 1 }
        let task = Task { [self] in
            let (data, output) = await respond(to: request, sources: sources)
            state.withLock { $0.running -= 1 }
            reply(data, output)
        }
        state.withLock { $0.tasks.append(task) }
    }

    /// Sends each thousandth once, however often a converter reports.
    private func makeReport() -> @Sendable (Double) -> Void {
        let last = OSAllocatedUnfairLock(initialState: 0)
        return { [progress] fraction in
            let permille = fraction.isFinite ? Int(min(max(fraction, 0), 1) * 1_000) : 0
            let isNew = last.withLock { last in
                guard permille > last else { return false }
                last = permille
                return true
            }
            if isNew { progress(permille) }
        }
    }

    private func respond(to request: Data, sources: [FileHandle]) async -> (Data, FileHandle?) {
        var response: ServiceResponse
        var handle: FileHandle?
        do {
            let request = try Wire.request(request)
            guard sources.count == 1 + request.others.count else { throw CodedError(.serviceProtocolError) }
            let output = try await TraceContext.$current.withValue(request.trace) {
                try await ServiceProgress.$report.withValue(makeReport()) { try await handler(request, sources, log) }
            }
            handle = output.handle
            response = ServiceResponse(parts: output.parts, notices: output.notices)
        } catch is CancellationError {
            response = ServiceResponse(wasCancelled: true)
        } catch {
            response = ServiceResponse(errorCode: (error as? CodedError)?.code ?? .internalError)
        }
        response.eventCount = sentCount()
        // An empty reply is read as SERVICE_PROTOCOL_ERROR by the client.
        do { return (try Wire.encode(response), handle) } catch { return (Data(), nil) }
    }
}
