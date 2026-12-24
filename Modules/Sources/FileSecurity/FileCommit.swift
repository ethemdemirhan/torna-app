import Foundation
import Observability

public struct Placement: Sendable {
    public let url: URL
    public let byteCount: Int64
    /// False on file systems without exclusive rename. The file is complete, but was visible while written.
    public let isAtomic: Bool
}

/// Places an output in a folder without ever replacing an existing file.
public enum FileCommit {
    typealias Rename = (_ folder: Int32, _ from: String, _ to: String) -> Int32
    private static let attempts = 1...1_000

    public static func place(
        _ source: FileHandle, in folder: URL, name: OutputName, maximumBytes: Int64, requireQuarantine: Bool
    ) throws -> Placement {
        try checkSource(source)
        return try place(
            source, in: folder, name: name, maximumBytes: maximumBytes, requireQuarantine: requireQuarantine,
            rename: exclusiveRename)
    }

    /// The service may have been taken over by a file. A pipe or a device would block or never end.
    @discardableResult
    private static func checkSource(_ source: FileHandle) throws -> Int64 {
        do { return try FileAccess.regularFileSize(source) } catch { throw CodedError(.serviceProtocolError) }
    }

    static func exclusiveRename(_ folder: Int32, _ from: String, _ to: String) -> Int32 {
        renameatx_np(folder, from, folder, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }

    static func place(
        _ source: FileHandle, in folder: URL, name: OutputName, maximumBytes: Int64, requireQuarantine: Bool,
        rename: Rename
    ) throws -> Placement {
        try place(
            source, in: folder, candidate: name.candidate, maximumBytes: maximumBytes,
            requireQuarantine: requireQuarantine, rename: rename)
    }

    /// `finish` runs on every written file before it is flushed and checked.
    static func place(
        _ source: FileHandle, in folder: URL, candidate: (Int) -> String, maximumBytes: Int64, requireQuarantine: Bool,
        finish: (FileHandle) throws -> Void = { _ in }, rename: Rename
    ) throws -> Placement {
        // All later calls are relative to this descriptor, so swapping the folder path has no effect.
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failure(errno) }
        defer { close(directory) }

        let temporaryName = ".\(UUID().uuidString).tmp"
        let temporary = try create(temporaryName, in: directory)
        var remove: String? = temporaryName
        defer { if let remove { unlinkat(directory, remove, 0) } }

        let count = try fill(
            temporary, from: source, maximumBytes: maximumBytes, requireQuarantine: requireQuarantine, finish: finish)
        for number in attempts {
            let target = candidate(number)
            let status = rename(directory, temporaryName, target)
            switch status {
            case 0:
                remove = nil
                return Placement(url: folder.appending(path: target), byteCount: count, isAtomic: true)
            case EEXIST:
                continue
            case ENOTSUP, EINVAL:
                return try placeWithoutRename(
                    temporary, in: directory, folder: folder, candidate: candidate, count: count,
                    requireQuarantine: requireQuarantine, finish: finish)
            default:
                throw failure(status)
            }
        }
        throw CodedError(.outputNameUnavailable)
    }

    /// Places the parts of `source` as files in one new folder. The folder appears only when it is complete.
    public static func placeFolder(
        _ source: FileHandle, parts: [Int64], in folder: URL, name: OutputName, maximumBytes: Int64,
        requireQuarantine: Bool
    ) throws -> Placement {
        // The sizes have to cover the file exactly. This also keeps the sums below from overflowing.
        var left = try checkSource(source)
        for part in parts {
            guard part > 0, part <= left else { throw CodedError(.serviceProtocolError) }
            left -= part
        }
        guard left == 0 else { throw CodedError(.serviceProtocolError) }
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failure(errno) }
        defer { close(directory) }
        let temporaryName = ".\(UUID().uuidString).tmp"
        guard mkdirat(directory, temporaryName, 0o755) == 0 else { throw failure(errno) }
        let inner = openat(directory, temporaryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard inner >= 0 else {
            unlinkat(directory, temporaryName, AT_REMOVEDIR)
            throw failure(errno)
        }
        defer { close(inner) }
        var written: [String] = []
        do {
            var offset: Int64 = 0
            for (index, size) in parts.enumerated() {
                let partName = name.part(index + 1, of: parts.count)
                let file = try create(partName, in: inner)
                written.append(partName)
                try fill(file, from: source, range: offset..<(offset + size), maximumBytes: maximumBytes - offset,
                         requireQuarantine: requireQuarantine)
                offset += size
            }
            for number in attempts {
                let target = name.folderCandidate(number)
                if renameatx_np(directory, temporaryName, directory, target, UInt32(RENAME_EXCL)) == 0 {
                    return Placement(
                        url: folder.appending(path: target, directoryHint: .isDirectory), byteCount: offset, isAtomic: true)
                }
                guard errno == EEXIST else { throw failure(errno) }
            }
            throw CodedError(.outputNameUnavailable)
        } catch {
            for file in written { unlinkat(inner, file, 0) }
            unlinkat(directory, temporaryName, AT_REMOVEDIR)
            throw error
        }
    }

    /// Places an unpacked archive as one new folder. `parts` are the sizes of the manifest and of the contents.
    public static func placeTree(
        _ source: FileHandle, parts: [Int64], in folder: URL, name: OutputName, limits: Limits, namesSingleFile: Bool = false,
        requireQuarantine: Bool
    ) throws -> Placement {
        guard parts.count == 2, (1...Int64(ArchiveManifest.maximumBytes)).contains(parts[0]), parts[1] >= 0
        else { throw CodedError(.serviceProtocolError) }
        let data = try FileAccess.read(source, at: 0, count: Int(parts[0]))
        guard data.count == Int(parts[0]) else { throw CodedError(.serviceProtocolError) }
        var manifest = try ArchiveManifest(reading: data, limits: limits)
        if namesSingleFile, manifest.files.count == 1, manifest.files[0].path == ArchiveManifest.unnamed {
            manifest = try ArchiveManifest(files: [.init(path: name.folderCandidate(1), byteCount: manifest.files[0].byteCount)], limits: limits)
        }
        guard manifest.files.reduce(0, { $0 + $1.byteCount }) == parts[1],
              try FileAccess.regularFileSize(source) == parts[0] + parts[1] else { throw CodedError(.serviceProtocolError) }

        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failure(errno) }
        defer { close(directory) }
        let temporaryName = ".\(UUID().uuidString).tmp"
        guard mkdirat(directory, temporaryName, 0o755) == 0 else { throw failure(errno) }
        do {
            var offset = parts[0]
            for file in manifest.files {
                try Task.checkCancellation()
                try placeInTree(file, from: source, at: offset, root: (directory, temporaryName), requireQuarantine: requireQuarantine)
                offset += file.byteCount
            }
            for number in attempts {
                let target = name.folderCandidate(number)
                if renameatx_np(directory, temporaryName, directory, target, UInt32(RENAME_EXCL)) == 0 {
                    return Placement(
                        url: folder.appending(path: target, directoryHint: .isDirectory), byteCount: parts[1], isAtomic: true)
                }
                guard errno == EEXIST else { throw failure(errno) }
            }
            throw CodedError(.outputNameUnavailable)
        } catch {
            // Everything inside was created here a moment ago.
            do { try FileManager.default.removeItem(at: folder.appending(path: temporaryName)) } catch {
                throw CodedError(.outputWriteFailed)
            }
            throw error
        }
    }

    /// Every folder is opened relative to the one above it and never through a link.
    private static func placeInTree(
        _ file: ArchiveManifest.File, from source: FileHandle, at offset: Int64, root: (directory: Int32, name: String),
        requireQuarantine: Bool
    ) throws {
        var parts = file.components
        guard let name = parts.popLast() else { throw CodedError(.inputArchiveUnsafe) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = openat(root.directory, root.name, flags)
        guard current >= 0 else { throw failure(errno) }
        defer { close(current) }
        for part in parts {
            guard mkdirat(current, part, 0o755) == 0 || errno == EEXIST else { throw failure(errno) }
            let next = openat(current, part, flags)
            guard next >= 0 else { throw failure(errno) }
            close(current)
            current = next
        }
        // 0644: programs and scripts from an archive are never executable right away.
        try fill(
            try create(name, in: current), from: source, range: offset..<(offset + file.byteCount),
            maximumBytes: file.byteCount, requireQuarantine: requireQuarantine)
    }

    private static func placeWithoutRename(
        _ temporary: FileHandle, in directory: Int32, folder: URL, candidate: (Int) -> String, count: Int64,
        requireQuarantine: Bool, finish: (FileHandle) throws -> Void
    ) throws -> Placement {
        for number in attempts {
            let target = candidate(number)
            let output: FileHandle
            do { output = try create(target, in: directory) } catch let error as CodedError
                where error.code == .outputNameUnavailable { continue }
            do {
                try fill(output, from: temporary, maximumBytes: count, requireQuarantine: requireQuarantine, finish: finish)
            } catch {
                unlinkat(directory, target, 0)
                throw error
            }
            return Placement(url: folder.appending(path: target), byteCount: count, isAtomic: false)
        }
        throw CodedError(.outputNameUnavailable)
    }

    private static func create(_ name: String, in directory: Int32) throws -> FileHandle {
        let descriptor = openat(directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw failure(errno) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    @discardableResult
    private static func fill(
        _ target: FileHandle, from source: FileHandle, range: Range<Int64>? = nil, maximumBytes: Int64,
        requireQuarantine: Bool, finish: (FileHandle) throws -> Void = { _ in }
    ) throws -> Int64 {
        let count = try FileAccess.copy(
            from: source, range: range, to: target, maximumBytes: maximumBytes,
            tooLarge: .outputTooLarge, writeFailure: .outputWriteFailed)
        // Shorter when the file shrank in the meantime.
        if let range, count != range.upperBound - range.lowerBound { throw CodedError(.serviceProtocolError) }
        try finish(target)
        guard fsync(target.fileDescriptor) == 0 else { throw failure(errno) }
        if requireQuarantine, !FileAccess.isQuarantined(target) { throw CodedError(.outputQuarantineMissing) }
        return count
    }

    static func failure(_ code: Int32) -> CodedError {
        switch code {
        case EEXIST: CodedError(.outputNameUnavailable)
        case ENOSPC, EDQUOT: CodedError(.diskFull)
        case EPERM, EACCES, EROFS: CodedError(.outputFolderDenied)
        default: CodedError(.outputWriteFailed)
        }
    }
}
