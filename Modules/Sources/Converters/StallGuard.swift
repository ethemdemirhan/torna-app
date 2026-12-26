import AVFoundation
import Foundation

/// AVFoundation waits for ever when it cannot decode the pictures of a composition. Since macOS 27.3 not even
/// `cancelReading` ends that wait. So the system waits on a queue that nobody needs, and the job goes on without it.
/// A wait that never ends keeps its thread until the service process ends.
final class StallGuard: @unchecked Sendable {
    private let reader: AVAssetReader
    private let limit: Double
    private let lock = NSLock()
    private var isStalled = false

    /// `seconds` is the time for one frame, not for the whole movie.
    init(_ reader: AVAssetReader, seconds: Double) { (self.reader, limit) = (reader, seconds) }

    /// The next sample of `output`, or nil at the end and after a stall. The reader then has a status that counts as damaged.
    /// Sound may wait for the picture, so its own time is not limited. It ends when the picture stalls.
    func reading(_ output: AVAssetReaderOutput, isLimited: Bool = true) -> () -> CMSampleBuffer? {
        let queue = DispatchQueue(label: "sample-reader", qos: .userInitiated)
        return { [self] in
            let answer = Answer(output)
            queue.async { answer.fetch() }
            // This clock stands still while the Mac sleeps.
            let end = DispatchTime.now() + limit
            while answer.isReady.wait(timeout: .now() + min(0.25, limit / 4)) == .timedOut {
                if isLimited, DispatchTime.now() > end { stop() }
                if hasStalled { return nil }
            }
            return answer.sample
        }
    }

    private var hasStalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStalled
    }

    private func stop() {
        lock.lock()
        isStalled = true
        lock.unlock()
        reader.cancelReading()
    }

    /// Written before the signal and read after it, so only one thread uses it at a time.
    private final class Answer: @unchecked Sendable {
        let isReady = DispatchSemaphore(value: 0)
        private(set) var sample: CMSampleBuffer?
        private let output: AVAssetReaderOutput

        init(_ output: AVAssetReaderOutput) { self.output = output }

        func fetch() {
            autoreleasepool { sample = output.copyNextSampleBuffer() }
            isReady.signal()
        }
    }
}
