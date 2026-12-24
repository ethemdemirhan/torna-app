import Foundation
import Observability

public struct OpenedFile: Sendable {
    public let handle: FileHandle
    public let byteCount: Int64
    public let isQuarantined: Bool
}

/// Opens a source once. Later steps use the descriptor, never the path again.
public enum FileAccess {
    public static func open(_ url: URL, maximumBytes: Int64) throws -> OpenedFile {
        // O_NONBLOCK keeps a named pipe from blocking the caller before fstat can reject it.
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw CodedError(errno == ELOOP ? .inputSymlinkRejected : .inputOpenFailed)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let size = try regularFileSize(handle)
        guard size > 0 else { throw CodedError(.inputEmpty) }
        guard size <= maximumBytes else { throw CodedError(.inputTooLarge) }
        return OpenedFile(handle: handle, byteCount: size, isQuarantined: isQuarantined(handle))
    }

    /// A document of the kind RTFD is a folder. Its text lies in one file with a fixed name.
    public static func open(_ url: URL, as format: FileFormat, maximumBytes: Int64) throws -> OpenedFile {
        guard format == .rtfd else { return try open(url, maximumBytes: maximumBytes) }
        let folder = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard folder >= 0 else { throw CodedError(errno == ELOOP ? .inputSymlinkRejected : .inputOpenFailed) }
        let parent = FileHandle(fileDescriptor: folder, closeOnDealloc: true)
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw CodedError(.inputTypeMismatch) }
        let descriptor = openat(folder, "TXT.rtf", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw CodedError(errno == ELOOP ? .inputSymlinkRejected : .inputDamaged) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let size = try regularFileSize(handle)
        guard size > 0 else { throw CodedError(.inputEmpty) }
        guard size <= maximumBytes else { throw CodedError(.inputTooLarge) }
        return OpenedFile(handle: handle, byteCount: size, isQuarantined: isQuarantined(parent) || isQuarantined(handle))
    }

    public static func regularFileSize(_ handle: FileHandle) throws -> Int64 {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { throw CodedError(.inputOpenFailed) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CodedError(.inputNotRegularFile) }
        return info.st_size
    }

    static func isQuarantined(_ handle: FileHandle) -> Bool {
        fgetxattr(handle.fileDescriptor, "com.apple.quarantine", nil, 0, 0, 0) >= 0
    }

    /// Reads at an absolute offset, so a shared descriptor position cannot be disturbed.
    public static func read(_ handle: FileHandle, at offset: Int64, count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        while true {
            let received = buffer.withUnsafeMutableBytes {
                pread(handle.fileDescriptor, $0.baseAddress, count, offset)
            }
            if received >= 0 { return Data(buffer.prefix(received)) }
            if errno != EINTR { throw CodedError(.inputOpenFailed) }
        }
    }

    /// Copies with a hard limit, whatever size the file claimed to have.
    @discardableResult
    static func copy(
        from source: FileHandle, range: Range<Int64>? = nil, to target: FileHandle?, maximumBytes: Int64,
        tooLarge: ErrorCode, writeFailure: ErrorCode, progress: (Int64) -> Void = { _ in }
    ) throws -> Int64 {
        let start = range?.lowerBound ?? 0
        var count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let left = range.map { $0.upperBound - start - count } ?? .max
            let chunk = left == 0 ? Data() : try read(source, at: start + count, count: Int(min(left, 1 << 20)))
            if chunk.isEmpty { return count }
            count += Int64(chunk.count)
            progress(count)
            guard count <= maximumBytes else { throw CodedError(tooLarge) }
            do { try target?.write(contentsOf: chunk) } catch {
                throw CodedError(isDiskFull(error) ? .diskFull : writeFailure)
            }
        }
    }

    /// Adds the whole of `file` to the end of `target`.
    public static func append(_ file: OpenedFile, to target: FileHandle) throws {
        try copy(from: file.handle, to: target, maximumBytes: file.byteCount,
                 tooLarge: .outputTooLarge, writeFailure: .outputWriteFailed)
    }

    private static func isDiskFull(_ error: any Error) -> Bool {
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace { return true }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError ?? error as NSError
        return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOSPC)
    }
}
