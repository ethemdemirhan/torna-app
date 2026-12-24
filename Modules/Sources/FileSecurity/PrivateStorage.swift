import Foundation
import Observability

/// Unpredictable 0700 folders for intermediate files.
public struct PrivateStorage: Sendable {
    public let root: URL

    public init(root: URL = FileManager.default.temporaryDirectory.appending(path: "work")) { self.root = root }

    public func withFolder<Value: Sendable>(_ body: (URL) async throws -> Value) async throws -> Value {
        let folder = root.appending(path: UUID().uuidString)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw CodedError(.tempFolderFailed) }
        let result: Result<Value, any Error>
        do { result = .success(try await body(folder)) } catch { result = .failure(error) }
        do { try FileManager.default.removeItem(at: folder) } catch {
            // A leftover is a privacy problem, but the job's own error is more useful to the user.
            if case .success = result { throw CodedError(.tempFolderFailed) }
        }
        return try result.get()
    }

    /// Writes clipboard content to a private file. The caller removes it with `discard`.
    public func stage(_ data: Data, name: String) throws -> URL {
        let folder = root.appending(path: UUID().uuidString)
        let url = folder.appending(path: name)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .withoutOverwriting)
        } catch { throw CodedError(.tempFolderFailed) }
        return url
    }

    public func discard(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url.deletingLastPathComponent()) } catch {
            throw CodedError(.tempFolderFailed)
        }
    }

    /// Shows other processes that this one is using the storage, for as long as it is kept.
    public struct Claim: Sendable {
        public let removed: Int
        fileprivate let handle: FileHandle
    }

    /// Call once at launch, before any job starts, and keep the result. Removes what an earlier run left,
    /// but nothing while another copy of the process is alive, because those files may be in use.
    public func claim() throws -> Claim {
        do {
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw CodedError(.tempFolderFailed) }
            // The system drops the lock when the process ends, also after a crash.
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var leftovers: [URL] = []
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                leftovers = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                for item in leftovers { try FileManager.default.removeItem(at: item) }
            }
            // Waits only while another process is cleaning up.
            guard flock(descriptor, LOCK_SH) == 0 else { throw CodedError(.tempFolderFailed) }
            return Claim(removed: leftovers.count, handle: handle)
        } catch { throw CodedError(.tempFolderFailed) }
    }

    /// Copies the shared descriptor into `folder`, so later changes to the source have no effect.
    public static func snapshot(
        _ source: FileHandle, into folder: URL, format: FileFormat, maximumBytes: Int64,
        progress: (Double) -> Void = { _ in }
    ) throws -> (url: URL, handle: FileHandle) {
        let size = try FileAccess.regularFileSize(source)
        guard size <= maximumBytes else { throw CodedError(.inputTooLarge) }
        // The output needs about as much room again.
        guard try freeBytes(folder) / 2 > size else { throw CodedError(.diskFull) }
        // AVFoundation chooses its parser by this fixed extension.
        let copy = folder.appending(path: "input.\(format.rawValue)")
        let descriptor = Darwin.open(copy.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CodedError(.inputSnapshotFailed) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let count = try FileAccess.copy(
            from: source, to: handle, maximumBytes: maximumBytes,
            tooLarge: .inputTooLarge, writeFailure: .inputSnapshotFailed,
            progress: { progress(Double($0) / Double(max(size, 1))) })
        guard count > 0 else { throw CodedError(.inputEmpty) }
        return (copy, handle)
    }

    private static func freeBytes(_ folder: URL) throws -> Int64 {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { throw CodedError(.tempFolderFailed) }
        return Int64(clamping: info.f_bavail) * Int64(info.f_bsize)
    }
}
