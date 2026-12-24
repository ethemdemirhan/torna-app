import FileSecurity
import Foundation
import Observability

/// ImageIO decodes cut JPG, HEIC and BMP files without reporting it and leaves the missing part grey.
/// These checks only answer one question: is the whole image there?
enum ImageStructure {
    static func check(_ url: URL, format: FileFormat) throws {
        if format == .png { return try PNGStructure.checkIntegrity(url) }
        let data: Data
        // The file is a private copy, so it cannot shrink while it is mapped.
        do { data = try Data(contentsOf: url, options: .mappedIfSafe) } catch { throw CodedError(.inputDamaged) }
        let isComplete = data.withUnsafeBytes { bytes in
            switch format {
            case .jpg: isCompleteJPEG(bytes)
            case .heic, .avif: isCompleteHEIC(bytes)
            case .webp: number(bytes, 4, 4).map { $0 >= 12 && $0 + 8 <= bytes.count } ?? false
            case .gif: isCompleteGIF(bytes)
            case .bmp: isCompleteBMP(bytes)
            case .tiff: isCompleteTIFF(bytes)
            default: true
            }
        }
        guard isComplete else { throw CodedError(.inputDamaged) }
    }

    /// Follows the markers until the end marker. Phones often append more data after it.
    private static func isCompleteJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 2
        var hasScan = false
        while position + 1 < bytes.count {
            guard bytes[position] == 0xFF else {
                // Inside compressed data: find the next marker candidate.
                guard hasScan, let base = bytes.baseAddress,
                      let next = memchr(base + position, 0xFF, bytes.count - position) else { return false }
                position = base.distance(to: UnsafeRawPointer(next))
                continue
            }
            switch bytes[position + 1] {
            case 0xD9: return hasScan
            case 0xFF: position += 1
            case 0x00, 0x01, 0xD0...0xD8: position += 2
            case let marker:
                guard let length = number(bytes, position + 2, 2, isBigEndian: true), length >= 2 else { return false }
                if marker == 0xDA { hasScan = true }
                position += 2 + length
            }
        }
        return false
    }

    /// Every top-level box has to end inside the file.
    private static func isCompleteHEIC(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 0
        while position < bytes.count {
            guard var size = number(bytes, position, 4, isBigEndian: true) else { return false }
            if size == 0 { return true }
            if size == 1 {
                guard let large = number(bytes, position + 8, 8, isBigEndian: true) else { return false }
                size = large
            }
            guard size >= 8, size <= bytes.count - position else { return false }
            position += size
        }
        return true
    }

    /// Follows the blocks until the end mark.
    private static func isCompleteGIF(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let flags = number(bytes, 10, 1) else { return false }
        func table(_ flags: Int) -> Int { flags & 0x80 == 0 ? 0 : 3 << (flags & 7 + 1) }
        var position = 13 + table(flags)
        while let mark = number(bytes, position, 1) {
            switch mark {
            case 0x3B: return true
            case 0x21: position += 2
            case 0x2C:
                guard let flags = number(bytes, position + 9, 1) else { return false }
                position += 11 + table(flags)
            default: return false
            }
            while let length = number(bytes, position, 1) {
                position += 1 + length
                if length == 0 { break }
            }
        }
        return false
    }

    private static func isCompleteBMP(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let start = number(bytes, 10, 4), let header = number(bytes, 14, 4), header >= 40,
              let width = number(bytes, 18, 4), let rawHeight = number(bytes, 22, 4),
              let bits = number(bytes, 28, 2), let compression = number(bytes, 30, 4),
              let imageSize = number(bytes, 34, 4) else { return headerSize(bytes) == 12 }
        // Run-length data has no fixed size, but its header must state one.
        guard compression == 0 || compression == 3 else { return start + imageSize <= bytes.count }
        let height = abs(Int(Int32(truncatingIfNeeded: rawHeight)))
        let (row, overflow) = width.multipliedReportingOverflow(by: bits)
        guard !overflow, height > 0 else { return false }
        return (row + 31) / 32 * 4 <= (bytes.count - start) / height
    }

    /// The old header without a compression field. ImageIO checks its size itself.
    private static func headerSize(_ bytes: UnsafeRawBufferPointer) -> Int? { number(bytes, 14, 4) }

    /// Every strip or tile has to lie inside the file.
    private static func isCompleteTIFF(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let isBig = bytes.first == 0x4D
        guard var directory = number(bytes, 4, 4, isBigEndian: isBig) else { return false }
        var seen: Set<Int> = []
        while directory != 0 {
            guard seen.insert(directory).inserted, seen.count <= 10_000,
                  let count = number(bytes, directory, 2, isBigEndian: isBig) else { return false }
            var tables: [Int: (type: Int, count: Int, start: Int)] = [:]
            for index in 0..<count {
                let entry = directory + 2 + index * 12
                guard let tag = number(bytes, entry, 2, isBigEndian: isBig),
                      let type = number(bytes, entry + 2, 2, isBigEndian: isBig),
                      let amount = number(bytes, entry + 4, 4, isBigEndian: isBig),
                      let value = number(bytes, entry + 8, 4, isBigEndian: isBig) else { return false }
                // Bytes per value for the types of the TIFF standard.
                let sizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8]
                let bytesUsed = amount * (sizes.indices.contains(type) ? sizes[type] : 0)
                guard bytesUsed <= 4 || value + bytesUsed <= bytes.count else { return false }
                guard [273, 279, 324, 325].contains(tag) else { continue }
                let size = type == 3 ? 2 : 4
                guard type == 3 || type == 4 else { return false }
                tables[tag] = (size, amount, amount * size <= 4 ? entry + 8 : value)
            }
            for (offsets, lengths) in [(273, 279), (324, 325)] {
                guard let offsets = tables[offsets], let lengths = tables[lengths] else { continue }
                guard offsets.count == lengths.count else { return false }
                for index in 0..<offsets.count {
                    guard let start = number(bytes, offsets.start + index * offsets.type, offsets.type, isBigEndian: isBig),
                          let length = number(bytes, lengths.start + index * lengths.type, lengths.type, isBigEndian: isBig),
                          start + length <= bytes.count else { return false }
                }
            }
            guard let next = number(bytes, directory + 2 + count * 12, 4, isBigEndian: isBig) else { return false }
            directory = next
        }
        return !seen.isEmpty
    }

    private static func number(
        _ bytes: UnsafeRawBufferPointer, _ offset: Int, _ length: Int, isBigEndian: Bool = false
    ) -> Int? {
        guard offset >= 0, offset <= bytes.count - length else { return nil }
        var value: UInt64 = 0
        for index in 0..<length { value = value << 8 | UInt64(bytes[offset + (isBigEndian ? index : length - 1 - index)]) }
        return Int(exactly: value)
    }
}
