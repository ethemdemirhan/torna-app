import Foundation
import Observability

public struct MovedFile: Sendable {
    public let url: URL
    /// The new volume could not hold every tag, permission or date.
    public let lostAttributes: Bool
}

/// The only code that may remove an original. It never replaces a file, and on another volume
/// the source goes only after the copy was read back and compared.
public enum FileMove {
    /// Returns 0 or an errno value.
    typealias Rename = (_ from: Int32, _ name: String, _ to: Int32, _ target: String) -> Int32
    private static let attempts = 1...1_000

    public static func move(_ source: URL, into folder: URL) throws -> MovedFile {
        try move(source, into: folder) { renameatx_np($0, $1, $2, $3, UInt32(RENAME_EXCL)) == 0 ? 0 : errno }
    }

    static func move(
        _ source: URL, into folder: URL, beforeRemoval: () throws -> Void = {}, rename: Rename
    ) throws -> MovedFile {
        let name = source.lastPathComponent
        let origin = open(source.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard origin >= 0 else { throw CodedError(errno == ENOENT ? .inputOpenFailed : .moveSourceDenied) }
        defer { close(origin) }
        let target = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard target >= 0 else { throw FileCommit.failure(errno) }
        defer { close(target) }

        let (from, to, item) = (try status(origin), try status(target), try status(name, in: origin))
        let isFolder = item.st_mode & S_IFMT == S_IFDIR
        guard item.st_mode & S_IFMT != S_IFLNK else { throw CodedError(.inputSymlinkRejected) }
        guard isFolder || item.st_mode & S_IFMT == S_IFREG else { throw CodedError(.inputNotRegularFile) }
        guard !isSame(from, to), !isSame(item, to) else { throw CodedError(.moveDestinationInvalid) }

        // Only the name depends on this answer, so asking by path is safe.
        let isPackage: Bool
        do { isPackage = try source.resourceValues(forKeys: [.isPackageKey]).isPackage == true } catch { isPackage = false }
        for number in attempts {
            let candidate = Self.candidate(name, number, keepsExtension: !isFolder || isPackage)
            let status = rename(origin, name, target, candidate)
            switch status {
            case 0:
                return MovedFile(url: folder.appending(path: candidate), lostAttributes: false)
            case EEXIST, ENOTEMPTY: continue
            case EINVAL where isFolder: throw CodedError(.moveDestinationInvalid)
            case EXDEV, ENOTSUP, EINVAL:
                guard !isFolder else { throw CodedError(.moveFolderUnsupported) }
                return try copyAndRemove(name, item, in: origin, to: folder, target, beforeRemoval)
            case ENOENT: throw CodedError(.inputOpenFailed)
            default: throw FileCommit.failure(status)
            }
        }
        throw CodedError(.outputNameUnavailable)
    }

    private static func copyAndRemove(
        _ name: String, _ item: stat, in origin: Int32, to folder: URL, _ target: Int32, _ beforeRemoval: () throws -> Void
    ) throws -> MovedFile {
        let descriptor = openat(origin, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw CodedError(.inputOpenFailed) }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard isUnchanged(item, try status(descriptor)) else { throw CodedError(.moveSourceChanged) }

        var lostAttributes = false
        let placed = try FileCommit.place(
            source, in: folder, candidate: { candidate(name, $0, keepsExtension: true) }, maximumBytes: item.st_size,
            requireQuarantine: FileAccess.isQuarantined(source),
            finish: { copy in
                // Tags, permissions and dates. Some file systems cannot hold all of them.
                if fcopyfile(descriptor, copy.fileDescriptor, nil, copyfile_flags_t(COPYFILE_METADATA)) != 0 { lostAttributes = true }
            }, rename: FileCommit.exclusiveRename)
        let placedName = placed.url.lastPathComponent
        do {
            let copy = openat(target, placedName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard copy >= 0 else { throw CodedError(.outputInvalid) }
            try compare(source, FileHandle(fileDescriptor: copy, closeOnDealloc: true))
            try beforeRemoval()
            // The name must still belong to the file that was copied, and nobody may have written to it.
            guard isUnchanged(item, try status(descriptor)), isUnchanged(item, try status(name, in: origin))
            else { throw CodedError(.moveSourceChanged) }
            guard unlinkat(origin, name, 0) == 0 else { throw CodedError(.moveSourceDenied) }
        } catch {
            // The source is still there, so the copy is the one to remove.
            unlinkat(target, placedName, 0)
            throw error
        }
        return MovedFile(url: placed.url, lostAttributes: lostAttributes)
    }

    private static func compare(_ left: FileHandle, _ right: FileHandle) throws {
        var offset: Int64 = 0
        while true {
            try Task.checkCancellation()
            let expected = try FileAccess.read(left, at: offset, count: 1 << 20)
            guard try FileAccess.read(right, at: offset, count: 1 << 20) == expected else { throw CodedError(.outputInvalid) }
            if expected.isEmpty { return }
            offset += Int64(expected.count)
        }
    }

    /// The user's own name is kept as it is. "photo.jpg" becomes "photo 2.jpg" when it is taken.
    static func candidate(_ name: String, _ number: Int, keepsExtension: Bool) -> String {
        guard number > 1 else { return name }
        // The dot in a folder name such as "v1.2" does not start an extension.
        let suffix = keepsExtension ? (name as NSString).pathExtension : ""
        let ending = suffix.isEmpty ? " \(number)" : " \(number).\(suffix)"
        var base = suffix.isEmpty ? name : (name as NSString).deletingPathExtension
        while base.utf8.count + ending.utf8.count > 255, !base.isEmpty { base.removeLast() }
        return base + ending
    }

    private static func status(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CodedError(.inputOpenFailed) }
        return info
    }

    private static func status(_ name: String, in folder: Int32) throws -> stat {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CodedError(.inputOpenFailed) }
        return info
    }

    private static func isSame(_ left: stat, _ right: stat) -> Bool { left.st_dev == right.st_dev && left.st_ino == right.st_ino }

    private static func isUnchanged(_ left: stat, _ right: stat) -> Bool {
        isSame(left, right) && left.st_size == right.st_size
            && left.st_mtimespec.tv_sec == right.st_mtimespec.tv_sec && left.st_mtimespec.tv_nsec == right.st_mtimespec.tv_nsec
    }
}
