import Foundation

/// For system functions that wait. macOS gives Swift tasks one thread per processor core. AVFoundation and the AVIF
/// encoder need such a thread while they are waited for, so when every one of them waits, none of them ever ends.
enum OwnThread {
    static func run<Value>(_ work: @escaping () throws -> Value) async throws -> Value {
        let job = Job(work)
        await withTaskCancellationHandler { await job.run() } onCancel: { job.cancel() }
        guard let result = job.result else { throw CancellationError() }
        return try result.get()
    }

    /// Works in a task and on a thread of its own.
    static func checkCancellation() throws {
        guard !Thread.current.isCancelled, !Task.isCancelled else { throw CancellationError() }
    }

    /// The task waits until the thread is done, so only one of them uses the objects at a time.
    /// Only `cancel` may come from elsewhere, and a thread allows that.
    private final class Job<Value>: @unchecked Sendable {
        private(set) var result: Result<Value, any Error>?
        private let work: () throws -> Value
        private var thread = Thread()
        private let lock = NSLock()
        private var isCancelled = false
        private var isStarted = false
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ work: @escaping () throws -> Value) {
            self.work = work
            thread = Thread { [unowned self] in
                result = Result { try autoreleasepool { try self.work() } }
                continuation?.resume()
            }
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 << 20
        }

        /// A thread that is cancelled before its start never runs, and nobody would answer.
        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            isCancelled = true
            if isStarted { thread.cancel() }
        }

        func run() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                defer { lock.unlock() }
                guard !isCancelled else { return continuation.resume() }
                self.continuation = continuation
                isStarted = true
                thread.start()
            }
        }
    }
}
