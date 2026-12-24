import Foundation
import Observability

/// Read-only view of the container of old Office files (OLE2). Untrusted, so every chain of sectors has an end.
public struct CompoundFile {
    public static let signature: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    private static let end = 0xFFFF_FFFE

    private struct Entry {
        let start: Int
        let size: Int
    }

    private let data: Data
    private let sectorSize: Int
    private let smallLimit: Int
    private var table: [UInt32] = []
    private var smallTable: [UInt32] = []
    private var small = Data()
    private var entries: [String: Entry] = [:]

    public init(_ handle: FileHandle, limits: Limits) throws {
        let size = try FileAccess.regularFileSize(handle)
        guard size <= limits.documentBytes else { throw CodedError(.inputTooLarge) }
        data = try FileAccess.read(handle, at: 0, count: Int(size))
        guard data.prefix(8) == Data(Self.signature), let shift = data.number(30, 2), let smallShift = data.number(32, 2),
              shift == 9 || shift == 12, smallShift == 6, let limit = data.number(56, 4), limit == 4_096
        else { throw CodedError(.inputDamaged) }
        (sectorSize, smallLimit) = (1 << shift, limit)
        let sectors = data.count / sectorSize

        // The list of sectors that hold the allocation table: 109 in the header, the rest in a chain.
        var places = (0..<109).compactMap { data.number(76 + 4 * $0, 4) }.filter { $0 < sectors }
        var next = data.number(68, 4) ?? Self.end
        var steps = 0
        while next < sectors {
            steps += 1
            guard steps <= sectors else { throw CodedError(.inputArchiveUnsafe) }
            let sector = self.sector(next)
            let count = sectorSize / 4 - 1
            places += (0..<count).compactMap { sector.number(4 * $0, 4) }.filter { $0 < sectors }
            next = sector.number(4 * count, 4) ?? Self.end
        }
        guard places.count <= sectors else { throw CodedError(.inputArchiveUnsafe) }
        table = places.flatMap { Self.numbers(sector($0)) }

        let directory = try chain(from: data.number(48, 4) ?? Self.end)
        for start in stride(from: 0, to: directory.count - 127, by: 128) {
            guard let length = directory.number(start + 64, 2), (2...64).contains(length), let kind = directory.number(start + 66, 1),
                  let first = directory.number(start + 116, 4), let size = directory.number(start + 120, 4) else { continue }
            let units = stride(from: 0, to: length - 2, by: 2).compactMap { directory.number(start + $0, 2) }.map(UInt16.init(truncatingIfNeeded:))
            let name = String(decoding: units, as: UTF16.self)
            if kind == 5 { small = try chain(from: first).prefix(size) }
            // The first one wins. Embedded documents repeat the names further down.
            if kind == 2, entries[name] == nil { entries[name] = Entry(start: first, size: size) }
        }
        smallTable = Self.numbers(try chain(from: data.number(60, 4) ?? Self.end))
    }

    public func contains(_ name: String) -> Bool { entries[name] != nil }

    /// Returns nil when there is no such stream.
    public func read(_ name: String) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        let content = entry.size < smallLimit ? try smallChain(from: entry.start) : try chain(from: entry.start)
        guard content.count >= entry.size else { throw CodedError(.inputDamaged) }
        return Data(content.prefix(entry.size))
    }

    private func sector(_ index: Int) -> Data {
        let start = min((index + 1) * sectorSize, data.count)
        return Data(data[start..<min(start + sectorSize, data.count)])
    }

    private func chain(from start: Int) throws -> Data {
        var (result, next, steps) = (Data(), start, 0)
        while next < table.count {
            steps += 1
            guard steps <= data.count / sectorSize else { throw CodedError(.inputArchiveUnsafe) }
            result += sector(next)
            next = Int(table[next])
        }
        return result
    }

    private func smallChain(from start: Int) throws -> Data {
        var (result, next, steps) = (Data(), start, 0)
        while next < smallTable.count {
            steps += 1
            guard steps <= small.count / 64 + 1 else { throw CodedError(.inputArchiveUnsafe) }
            let place = min(next * 64, small.count)
            result += small.dropFirst(place).prefix(64)
            next = Int(smallTable[next])
        }
        return result
    }

    private static func numbers(_ data: Data) -> [UInt32] {
        stride(from: 0, to: data.count - 3, by: 4).compactMap { data.number($0, 4).map(UInt32.init(truncatingIfNeeded:)) }
    }
}

extension Data {
    /// A little-endian number. Nil outside the data.
    public func number(_ offset: Int, _ length: Int) -> Int? {
        guard offset >= 0, length >= 0, offset + length <= count else { return nil }
        return (0..<length).reduce(0) { $0 | Int(self[startIndex + offset + $1]) << (8 * $1) }
    }
}
