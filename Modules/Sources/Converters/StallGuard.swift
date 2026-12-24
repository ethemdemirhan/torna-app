import AVFoundation
import Foundation

/// AVFoundation waits for ever when it cannot decode the pictures of a composition. Cancelling from another thread
/// ends the wait, and the reader then has a status that counts as damaged.
final class StallGuard: @unchecked Sendable {
    private let reader: AVAssetReader
    private let limit: Double
    private let lock = NSLock()
    private var started: DispatchTime?
    private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))

    /// `seconds` is the time for one frame, not for the whole movie.
    init(_ reader: AVAssetReader, seconds: Double) {
        (self.reader, limit) = (reader, seconds)
        timer.schedule(deadline: .now() + seconds / 4, repeating: seconds / 4)
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
    }

    deinit { timer.cancel() }

    func next(_ output: AVAssetReaderOutput) -> CMSampleBuffer? {
        mark(.now())
        defer { mark(nil) }
        return output.copyNextSampleBuffer()
    }

    private func mark(_ time: DispatchTime?) {
        lock.lock()
        defer { lock.unlock() }
        started = time
    }

    private func check() {
        lock.lock()
        let begin = started
        lock.unlock()
        // This clock stands still while the Mac sleeps.
        if let begin, Double(DispatchTime.now().uptimeNanoseconds - begin.uptimeNanoseconds) / 1e9 > limit { reader.cancelReading() }
    }
}
