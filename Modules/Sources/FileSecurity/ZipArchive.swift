import Compression
import Foundation
import Observability
import zlib

public enum Checksum {
    public static func crc32(_ data: Data, continuing value: UInt32 = 0) -> UInt32 {
        data.withUnsafeBytes {
            UInt32(truncatingIfNeeded: zlib.crc32(uLong(value), $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)))
        }
    }
}

/// Read-only view of an untrusted ZIP file. Nothing is ever extracted to disk.
/// The whole directory is checked before the first entry is read.
public struct ZipArchive {
    private struct Entry {
        let method: Int
        let compressed: Int64
        let size: Int64
        let checksum: UInt32
        let offset: Int64
    }

    private static let largeEntry: Int64 = 10_000_000
    private let handle: FileHandle
    private let limits: Limits
    private var entries: [String: Entry] = [:]
    /// In the order of the archive. Folders end with "/".
    public private(set) var names: [String] = []

    public init(_ handle: FileHandle, limits: Limits) throws {
        self.handle = handle
        self.limits = limits
        let fileSize = try FileAccess.regularFileSize(handle)
        let tailStart = max(0, fileSize - 65_557)
        let tail = Self.Reader(try FileAccess.read(handle, at: tailStart, count: Int(fileSize - tailStart)))
        // The end record is the last one whose comment fills the rest of the file exactly.
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            tail.number($0, 4) == 0x0605_4B50 && $0 + 22 + (tail.number($0 + 20, 2) ?? -1) == tail.count
        }), let count = tail.number(end + 10, 2), let directorySize = tail.number(end + 12, 4),
            let directoryStart = tail.number(end + 16, 4) else { throw CodedError(.inputDamaged) }
        // Values of 0xFFFF mean ZIP64, which no document within our limits needs.
        guard count <= limits.archiveEntries, directorySize <= 50_000_000 else { throw CodedError(.inputTooLarge) }
        guard Int64(directoryStart + directorySize) <= fileSize else { throw CodedError(.inputDamaged) }

        let directory = Self.Reader(try FileAccess.read(handle, at: Int64(directoryStart), count: directorySize))
        var position = 0
        var (totalSize, totalCompressed): (Int64, Int64) = (0, 0)
        for _ in 0..<count {
            guard directory.number(position, 4) == 0x0201_4B50, let flags = directory.number(position + 8, 2),
                  let method = directory.number(position + 10, 2), let checksum = directory.number(position + 16, 4),
                  let compressed = directory.number(position + 20, 4), let size = directory.number(position + 24, 4),
                  let nameLength = directory.number(position + 28, 2), let extra = directory.number(position + 30, 2),
                  let comment = directory.number(position + 32, 2), let mode = directory.number(position + 40, 2),
                  let offset = directory.number(position + 42, 4),
                  let nameData = directory.bytes(position + 46, nameLength),
                  let name = String(bytes: nameData, encoding: .utf8) else { throw CodedError(.inputDamaged) }
            position += 46 + nameLength + extra + comment
            guard flags & 0x41 == 0 else { throw CodedError(.inputProtected) }
            guard Self.isSafe(name), mode & 0xF000 != 0xA000, entries[name] == nil
            else { throw CodedError(.inputArchiveUnsafe) }
            let entry = Entry(
                method: method, compressed: Int64(compressed), size: Int64(size),
                checksum: UInt32(checksum), offset: Int64(offset))
            totalSize += entry.size
            totalCompressed += entry.compressed
            guard totalSize <= limits.archiveBytes else { throw CodedError(.inputTooLarge) }
            guard entry.size <= Self.largeEntry || entry.size <= entry.compressed * limits.archiveRatio
            else { throw CodedError(.inputArchiveUnsafe) }
            entries[name] = entry
            names.append(name)
        }
        // More packed data than the file holds means that entries share the same bytes.
        guard totalCompressed <= fileSize else { throw CodedError(.inputArchiveUnsafe) }
    }

    public func size(of name: String) -> Int64? { entries[name]?.size }

    public func contains(_ name: String) -> Bool { entries[name] != nil }

    /// Returns nil when there is no such entry.
    public func read(_ name: String) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        guard entry.size <= limits.archivePartBytes, entry.compressed <= limits.archivePartBytes
        else { throw CodedError(.inputTooLarge) }
        let header = Self.Reader(try FileAccess.read(handle, at: entry.offset, count: 30))
        guard header.number(0, 4) == 0x0403_4B50, let nameLength = header.number(26, 2),
              let extra = header.number(28, 2) else { throw CodedError(.inputDamaged) }
        let packed = try FileAccess.read(
            handle, at: entry.offset + 30 + Int64(nameLength + extra), count: Int(entry.compressed))
        guard packed.count == Int(entry.compressed) else { throw CodedError(.inputDamaged) }
        let data = switch entry.method {
        case 0: packed
        case 8: try inflate(packed, expected: Int(entry.size))
        default: throw CodedError(.inputDamaged)
        }
        guard data.count == Int(entry.size), Checksum.crc32(data) == entry.checksum
        else { throw CodedError(.inputDamaged) }
        return data
    }

    /// Appends one entry to `target` piece by piece, so a large file never has to fit into memory.
    /// Without a target everything is only checked.
    public func extract(_ name: String, to target: FileHandle?, progress: (Int) -> Void = { _ in }) throws {
        guard let entry = entries[name] else { throw CodedError(.inputDamaged) }
        let header = Self.Reader(try FileAccess.read(handle, at: entry.offset, count: 30))
        guard header.number(0, 4) == 0x0403_4B50, let nameLength = header.number(26, 2),
              let extra = header.number(28, 2) else { throw CodedError(.inputDamaged) }
        var position = entry.offset + 30 + Int64(nameLength + extra)
        let end = position + entry.compressed
        func next(_ length: Int) throws -> Data {
            let chunk = try FileAccess.read(handle, at: position, count: Int(min(Int64(length), end - position)))
            position += Int64(chunk.count)
            return chunk
        }
        var (count, checksum): (Int64, UInt32) = (0, 0)
        func accept(_ chunk: Data) throws {
            try Task.checkCancellation()
            count += Int64(chunk.count)
            // More data than promised is how a zip bomb looks.
            guard count <= entry.size else { throw CodedError(.inputArchiveUnsafe) }
            checksum = Checksum.crc32(chunk, continuing: checksum)
            do { try target?.write(contentsOf: chunk) } catch { throw CodedError(.diskFull) }
            progress(chunk.count)
        }
        switch entry.method {
        case 0: while case let chunk = try next(1 << 20), !chunk.isEmpty { try accept(chunk) }
        case 8:
            do {
                let filter = try InputFilter(.decompress, using: .zlib) { (length: Int) throws -> Data? in
                    let chunk = try next(length)
                    return chunk.isEmpty ? nil : chunk
                }
                while let chunk = try filter.readData(ofLength: 1 << 18), !chunk.isEmpty { try accept(chunk) }
            } catch let error as CodedError { throw error } catch is CancellationError { throw CancellationError() } catch {
                throw CodedError(.inputDamaged)
            }
        default: throw CodedError(.inputDamaged)
        }
        guard count == entry.size, checksum == entry.checksum else { throw CodedError(.inputDamaged) }
    }

    /// Stops as soon as there is more data than the directory promised.
    private func inflate(_ packed: Data, expected: Int) throws -> Data {
        var position = 0
        var result = Data()
        do {
            let filter = try InputFilter(.decompress, using: .zlib) { (length: Int) -> Data? in
                let chunk = packed.dropFirst(position).prefix(length)
                position += chunk.count
                return chunk.isEmpty ? nil : Data(chunk)
            }
            while let chunk = try filter.readData(ofLength: 1 << 16), !chunk.isEmpty {
                result.append(chunk)
                guard result.count <= expected else { throw CodedError(.inputArchiveUnsafe) }
            }
        } catch let error as CodedError { throw error } catch { throw CodedError(.inputDamaged) }
        return result
    }

    private static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("/") && !name.contains("\\") && !name.contains(":")
            && !name.unicodeScalars.contains { $0.value < 0x20 }
            && !name.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    /// Little-endian numbers with bounds checks.
    private struct Reader {
        private let data: [UInt8]
        init(_ data: Data) { self.data = [UInt8](data) }
        var count: Int { data.count }

        func bytes(_ offset: Int, _ length: Int) -> ArraySlice<UInt8>? {
            guard offset >= 0, length >= 0, offset + length <= data.count else { return nil }
            return data[offset..<(offset + length)]
        }

        func number(_ offset: Int, _ length: Int) -> Int? {
            bytes(offset, length)?.reversed().reduce(0) { $0 << 8 | Int($1) }
        }
    }
}
