import Foundation

/// Ends the service when a file makes it use too much memory. macOS has no hard limit for this.
public enum MemoryGuard {
    public static func start(maximumBytes: UInt64, onExceeded: @escaping @Sendable () -> Void) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { if footprint() > maximumBytes { onExceeded() } }
        timer.resume()
        return timer
    }

    static func footprint() -> UInt64 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? info.ri_phys_footprint : 0
    }
}
