import Foundation
import Observability
import zlib

/// Walks the chunks of a PNG. ImageIO decodes cut or damaged files without reporting it,
/// which would silently produce a partly grey image.
struct PNGStructure {
    let width: Int
    let height: Int

    static func readHeader(_ url: URL) throws -> PNGStructure {
        let file = try open(url)
        let head = try read(file, 33)
        guard head.count == 33, head.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
              number(head, at: 8) == 13, head[12..<16] == Data("IHDR".utf8) else { throw CodedError(.inputDamaged) }
        let size = PNGStructure(width: Int(number(head, at: 16)), height: Int(number(head, at: 20)))
        guard size.width > 0, size.height > 0 else { throw CodedError(.inputDamaged) }
        return size
    }

    /// Requires intact checksums for all chunks that hold pixels, and a proper end.
    static func checkIntegrity(_ url: URL) throws {
        let file = try open(url)
        guard try read(file, 8).count == 8 else { throw CodedError(.inputDamaged) }
        var hasPixels = false
        while true {
            try Task.checkCancellation()
            let start = try read(file, 8)
            guard start.count == 8 else { throw CodedError(.inputDamaged) }
            var remaining = Int(number(start, at: 0))
            let type = start.suffix(4)
            var checksum = crc(0, Data(type))
            while remaining > 0 {
                let part = try read(file, min(remaining, 1 << 20))
                guard !part.isEmpty else { throw CodedError(.inputDamaged) }
                checksum = crc(checksum, part)
                remaining -= part.count
            }
            let stored = try read(file, 4)
            guard stored.count == 4 else { throw CodedError(.inputDamaged) }
            // An uppercase first letter marks a chunk that is needed to show the image.
            let isCritical = type.first.map { $0 & 0x20 == 0 } ?? true
            guard !isCritical || UInt(number(stored, at: 0)) == checksum else { throw CodedError(.inputDamaged) }
            if type == Data("IDAT".utf8) { hasPixels = true }
            if type == Data("IEND".utf8) {
                guard hasPixels else { throw CodedError(.inputDamaged) }
                return
            }
        }
    }

    private static func open(_ url: URL) throws -> FileHandle {
        do { return try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
    }

    private static func read(_ file: FileHandle, _ count: Int) throws -> Data {
        do { return Data(try file.read(upToCount: count) ?? Data()) } catch { throw CodedError(.inputDamaged) }
    }

    private static func number(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func crc(_ value: UInt, _ data: Data) -> UInt {
        data.withUnsafeBytes { UInt(crc32(uLong(value), $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
    }
}
