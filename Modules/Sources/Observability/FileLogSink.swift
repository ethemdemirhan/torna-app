import Foundation
import os

/// Appends JSON Lines to `events-YYYY-MM-DD-NNN.jsonl`. Files are 0600 inside a 0700 folder.
public final class FileLogSink: LogSink {
    public struct Policy: Sendable, Equatable {
        public var maximumFileBytes: Int
        public var retentionDays: Int

        public init(maximumFileBytes: Int = 5_000_000, retentionDays: Int = 14) {
            self.maximumFileBytes = max(1, maximumFileBytes)
            self.retentionDays = max(1, retentionDays)
        }
    }

    private struct State {
        var handle: FileHandle?
        var day = ""
        var bytes = 0
    }


    private let folder: URL
    private let policyState: OSAllocatedUnfairLock<Policy>
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(folder: URL, policy: Policy = Policy()) {
        self.folder = folder
        policyState = OSAllocatedUnfairLock(initialState: policy)
    }

    /// Takes effect with the next record, which also removes files that are now too old.
    public var policy: Policy {
        get { policyState.withLock { $0 } }
        set {
            policyState.withLock { $0 = newValue }
            state.withLock { $0 = State() }
        }
    }

    public func write(_ record: LogRecord) -> Bool {
        let policy = policy
        return state.withLock { state in
            do {
                var line = try record.jsonLine()
                line.append(0x0A)
                let day = Self.day(record.timestamp)
                if state.handle == nil || state.day != day || state.bytes + line.count > policy.maximumFileBytes {
                    try open(day: day, adding: line.count, now: record.timestamp, policy, &state)
                }
                guard let handle = state.handle else { return false }
                try handle.write(contentsOf: line)
                state.bytes += line.count
                return true
            } catch {
                // The caller counts the loss and reports it once writing works again.
                state = State()
                return false
            }
        }
    }

    private func open(day: String, adding count: Int, now: Date, _ policy: Policy, _ state: inout State) throws {
        state = State()
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try removeExpired(now: now, policy)

        for number in 1...999 {
            let suffix = String(1000 + number).dropFirst()
            let file = folder.appending(path: "events-\(day)-\(suffix).jsonl")
            let descriptor = Darwin.open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw CodedError(.outputWriteFailed) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard fchmod(descriptor, 0o600) == 0 else { throw CodedError(.outputWriteFailed) }
            let size = Int(try handle.seekToEnd())
            if size == 0 || size + count <= policy.maximumFileBytes {
                state = State(handle: handle, day: day, bytes: size)
                return
            }
        }
        throw CodedError(.outputWriteFailed)
    }

    private func removeExpired(now: Date, _ policy: Policy) throws {
        let oldest = Self.day(now.addingTimeInterval(-Double(policy.retentionDays) * 86_400))
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            guard name.hasPrefix("events-"), name.hasSuffix(".jsonl"), name.count == 27 else { continue }
            if name.dropFirst(7).prefix(10) < oldest {
                try FileManager.default.removeItem(at: folder.appending(path: name))
            }
        }
    }

    /// UTC day, matching the timestamps inside the file.
    private static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle().year().month().day())
    }
}
