import Compression
import FileSecurity
import Foundation
import Observability

/// Unpacks an archive into one private file. Names travel beside it and are never used as paths here.
enum ArchiveTools {
    struct Contents {
        let url: URL
        let manifest: ArchiveManifest
        /// Where the contents start, behind the list of names.
        let start: Int64
        /// Links and other things that are not files.
        let skipped: Int
        var parts: [Int64] { [start, manifest.files.reduce(0) { $0 + $1.byteCount }] }
    }

    static func extract(_ job: ToolJob) throws -> Contents {
        let input = try job.first()
        return try unpack(input.url, input.format, in: job.folder, limits: job.limits, progress: job.progress)
    }

    /// The manifest followed by all contents.
    static func unpack(
        _ input: URL, _ format: FileFormat, in folder: URL, limits: Limits, progress: @escaping (Double) -> Void
    ) throws -> Contents {
        let source = try Source(input, format, in: folder, limits: limits) { progress($0 * 0.5) }
        let share = format == .gz ? 0.5 : 0
        let manifest = try ArchiveManifest(files: source.files, limits: limits)
        let total = manifest.files.reduce(Int64(0)) { $0 + $1.byteCount }
        let data: Data
        do { data = try JSONEncoder().encode(manifest) } catch { throw CodedError(.internalError) }
        let url = folder.appending(path: "contents")
        let target = try create(url)
        do {
            try target.write(contentsOf: data)
            var written: Int64 = 0
            for index in manifest.files.indices {
                try Task.checkCancellation()
                try source.copy(index, to: target) {
                    written += Int64($0)
                    progress(share + (1 - share) * Double(written) / Double(max(1, total)))
                }
            }
            try target.close()
            if let unpacked = source.unpacked { try FileManager.default.removeItem(at: unpacked) }
        } catch let error as CodedError { throw error } catch is CancellationError { throw CancellationError() } catch {
            throw CodedError(.conversionFailed)
        }
        return Contents(url: url, manifest: manifest, start: Int64(data.count), skipped: source.skipped)
    }

    static func create(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CodedError(.tempFolderFailed) }
        do { return try FileHandle(forUpdating: url) } catch { throw CodedError(.tempFolderFailed) }
    }

    /// All kinds of archives look the same from here on.
    struct Source {
        private enum Kind { case zip(ZipArchive), tar([TarFile.Entry], FileHandle), single(FileHandle) }

        private let kind: Kind
        let files: [ArchiveManifest.File]
        let skipped: Int
        /// A helper file that is no longer needed afterwards.
        let unpacked: URL?

        init(_ url: URL, _ format: FileFormat, in folder: URL, limits: Limits, progress: (Double) -> Void) throws {
            var handle = try FileAccess.open(url, maximumBytes: limits.archiveFileBytes).handle
            if format == .zip {
                var limits = limits
                limits.archiveBytes = limits.extractedBytes
                let archive = try ZipArchive(handle, limits: limits)
                files = archive.names.filter { !$0.hasSuffix("/") && !ArchiveTools.isSystemFile($0) }
                    .map { .init(path: $0, byteCount: archive.size(of: $0) ?? 0) }
                (kind, skipped, unpacked) = (.zip(archive), 0, nil)
                return
            }
            if format == .gz {
                let name = try GzipFile.name(handle)
                let target = folder.appending(path: "unpacked")
                let writer = try ArchiveTools.create(target)
                let size = try GzipFile.unpack(handle, to: writer, limits: limits, progress: progress)
                do { try writer.close() } catch { throw CodedError(.diskFull) }
                unpacked = target
                do { handle = try FileHandle(forReadingFrom: target) } catch { throw CodedError(.tempFolderFailed) }
                guard try TypeValidation.isTar(handle) else {
                    let usable = name.flatMap { ArchiveManifest.isUsable($0) ? $0 : nil }
                    files = [.init(path: usable ?? ArchiveManifest.unnamed, byteCount: size)]
                    (kind, skipped) = (.single(handle), 0)
                    return
                }
            } else { unpacked = nil }
            let archive = try TarFile(handle, limits: limits)
            let list = archive.entries.filter { !ArchiveTools.isSystemFile($0.path) }
            files = list.map { .init(path: $0.path, byteCount: $0.byteCount) }
            (kind, skipped) = (.tar(list, handle), archive.skipped)
        }

        func copy(_ index: Int, to target: FileHandle?, progress: (Int) -> Void) throws {
            switch kind {
            case .zip(let archive): try archive.extract(files[index].path, to: target, progress: progress)
            case .tar(let entries, let handle):
                try TarFile.copy(entries[index], from: handle, to: target, progress: progress)
            case .single(let handle):
                try TarFile.copy(.init(path: "", offset: 0, byteCount: files[index].byteCount), from: handle, to: target, progress: progress)
            }
        }
    }

    /// Finder adds these for its own use.
    private static func isSystemFile(_ name: String) -> Bool {
        name.hasPrefix("__MACOSX/") || name.split(separator: "/").last == ".DS_Store"
    }
}

/// From one kind of archive to another. A GZ file holds a TAR file, because GZ itself knows no names.
public struct ArchiveConverter: Converter {
    private static let formats: Set<FileFormat> = [.zip, .tar, .gz]
    public var component: LogComponent { .archive }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        Self.formats.contains(input) && Self.formats.contains(output) && FormatCatalog.outputs(for: input).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let contents = try ArchiveTools.unpack(job.input, job.inputFormat, in: job.folder, limits: job.limits) { job.progress($0 * 0.4) }
        let source: FileHandle
        do { source = try FileHandle(forReadingFrom: contents.url) } catch { throw CodedError(.tempFolderFailed) }
        let target = try ArchiveTools.create(job.outputURL())
        do {
            if job.output == .zip {
                try Self.writeZip(contents, source, to: target) { job.progress(0.4 + $0 * 0.6) }
            } else {
                let packer = try job.output == .gz ? Packer(target) : nil
                try Self.writeTar(contents, source, progress: { job.progress(0.4 + $0 * 0.6) }) { data in
                    if let packer { try packer.write(data) } else { try target.write(contentsOf: data) }
                }
                try packer?.finish()
            }
            try target.close()
            try JSONEncoder().encode(contents.manifest).write(to: Self.list(job))
            try FileManager.default.removeItem(at: contents.url)
        } catch let error as CodedError { throw error } catch is CancellationError { throw CancellationError() } catch {
            throw CodedError(.conversionFailed)
        }
        return Conversion(outputs: [job.outputURL()], notices: contents.skipped > 0 ? [.linksDropped(contents.skipped)] : [])
    }

    /// The new archive has to hold the same names and sizes, and every checksum has to be right.
    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        var limits = job.limits
        // Our own output may be larger and packed better than an untrusted file is allowed to be.
        (limits.archiveFileBytes, limits.archiveRatio, limits.extractedBytes) = (.max, 2_000, .max)
        do {
            let expected = try JSONDecoder().decode(ArchiveManifest.self, from: Data(contentsOf: Self.list(job)))
            let source = try ArchiveTools.Source(output, job.output, in: job.folder, limits: limits) { _ in }
            guard source.files == expected.files else { throw CodedError(.outputInvalid) }
            // `FileHandle.nullDevice` failed now and then, so nothing is written at all.
            for index in source.files.indices { try source.copy(index, to: nil) { _ in } }
            if let unpacked = source.unpacked { try FileManager.default.removeItem(at: unpacked) }
            try FileManager.default.removeItem(at: Self.list(job))
        } catch is CancellationError { throw CancellationError() } catch { throw CodedError(.outputInvalid) }
    }

    private static func list(_ job: ConversionJob) -> URL { job.folder.appending(path: "list") }

    /// Calls `body` with every file and its content in small pieces.
    private static func pieces(
        _ contents: ArchiveTools.Contents, _ source: FileHandle, _ file: ArchiveManifest.File, _ position: inout Int64,
        _ progress: (Double) -> Void, _ body: (Data) throws -> Void
    ) throws {
        let end = position + file.byteCount
        while position < end {
            try Task.checkCancellation()
            try autoreleasepool {
                let data = try FileAccess.read(source, at: position, count: Int(min(1 << 20, end - position)))
                guard !data.isEmpty else { throw CodedError(.conversionFailed) }
                try body(data)
                position += Int64(data.count)
            }
            progress(Double(position - contents.start) / Double(max(1, contents.parts[1])))
        }
    }

    private static func writeTar(
        _ contents: ArchiveTools.Contents, _ source: FileHandle, progress: (Double) -> Void, _ write: (Data) throws -> Void
    ) throws {
        let now = Int64(Date().timeIntervalSince1970)
        var position = contents.start
        for file in contents.manifest.files {
            try write(TarFile.header(file.path, file.byteCount, modified: now))
            try pieces(contents, source, file, &position, progress, write)
            try write(TarFile.padding(file.byteCount))
        }
        try write(TarFile.ending)
    }

    private static func writeZip(
        _ contents: ArchiveTools.Contents, _ source: FileHandle, to target: FileHandle, progress: (Double) -> Void
    ) throws {
        // Numbers in this version of the format have 32 bits.
        let most = Int64(UInt32.max) - 1
        var directory = Data()
        var position = contents.start
        var offset: Int64 = 0
        for file in contents.manifest.files {
            guard file.byteCount <= most, offset <= most else { throw CodedError(.outputTooLarge) }
            let name = Data(file.path.utf8)
            func shared(_ checksum: UInt32, _ packed: Int64) -> Data {
                // Version, flags (names are UTF-8), method, time, date (1 January 1980), checksum, sizes, name length.
                numbers((20, 2), (0x800, 2), (file.byteCount > 0 ? 8 : 0, 2), (0, 2), (0x21, 2), (Int64(checksum), 4), (packed, 4),
                        (file.byteCount, 4), (Int64(name.count), 2), (0, 2))
            }
            try target.write(contentsOf: number(0x0403_4B50, 4) + shared(0, 0) + name)
            var (packed, checksum): (Int64, UInt32) = (0, 0)
            // The system refuses to pack nothing at all, so empty files are stored as they are.
            if file.byteCount > 0 {
                let filter = try OutputFilter(.compress, using: .zlib) {
                    guard let chunk = $0 else { return }
                    packed += Int64(chunk.count)
                    try target.write(contentsOf: chunk)
                }
                try pieces(contents, source, file, &position, progress) {
                    checksum = Checksum.crc32($0, continuing: checksum)
                    try filter.write($0)
                }
                try filter.finalize()
            }
            guard packed <= most else { throw CodedError(.outputTooLarge) }
            try target.seek(toOffset: UInt64(offset))
            try target.write(contentsOf: number(0x0403_4B50, 4) + shared(checksum, packed))
            try target.seekToEnd()
            directory += numbers((0x0201_4B50, 4), (20, 2))
            directory += shared(checksum, packed)
            directory += numbers((0, 2), (0, 2), (0, 2), (0, 4), (offset, 4))
            directory += name
            offset += 30 + Int64(name.count) + packed
        }
        guard offset + Int64(directory.count) <= most else { throw CodedError(.outputTooLarge) }
        let count = Int64(contents.manifest.files.count)
        try target.write(contentsOf: directory)
        try target.write(contentsOf: numbers(
            (0x0605_4B50, 4), (0, 4), (count, 2), (count, 2), (Int64(directory.count), 4), (offset, 4), (0, 2)))
    }

    /// Numbers with their lengths in bytes. One long sum of them takes the compiler many seconds.
    private static func numbers(_ fields: (Int64, Int)...) -> Data {
        fields.reduce(into: Data()) { $0 += number($1.0, $1.1) }
    }

    private static func number(_ value: Int64, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }

    /// Packs one stream and adds the checksum that GZ wants at the end.
    private final class Packer {
        private let target: FileHandle
        private let filter: OutputFilter
        private var checksum: UInt32 = 0
        private var count: Int64 = 0

        init(_ target: FileHandle) throws {
            self.target = target
            // No name, no time, made on a Unix system.
            try target.write(contentsOf: GzipFile.signature + Data([0, 0, 0, 0, 0, 0, 3]))
            filter = try OutputFilter(.compress, using: .zlib) { if let chunk = $0 { try target.write(contentsOf: chunk) } }
        }

        func write(_ data: Data) throws {
            guard !data.isEmpty else { return }
            checksum = Checksum.crc32(data, continuing: checksum)
            count += Int64(data.count)
            try filter.write(data)
        }

        func finish() throws {
            try filter.finalize()
            try target.write(contentsOf: number(Int64(checksum), 4) + number(count, 4))
        }
    }
}
