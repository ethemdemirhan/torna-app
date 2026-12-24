import Foundation
import Observability

/// Read-only view of an untrusted TAR file. All headers are checked before the first file is read.
public struct TarFile {
    public struct Entry: Sendable {
        public let path: String
        public let offset: Int64
        public let byteCount: Int64

        public init(path: String, offset: Int64, byteCount: Int64) {
            (self.path, self.offset, self.byteCount) = (path, offset, byteCount)
        }
    }

    static let block = 512
    private static let largestHeader: Int64 = 1_000_000
    public private(set) var entries: [Entry] = []
    /// Links, devices and pipes. They could point anywhere, so they are left out.
    public private(set) var skipped = 0

    /// The sum of a header is the only mark that every version of the format has.
    static func isHeader(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(block))
        guard bytes.count == block, bytes[0] != 0, let stated = number(bytes[148..<156]) else { return false }
        let sum = bytes.indices.reduce(Int64(0)) { $0 + ((148..<156).contains($1) ? 32 : Int64(bytes[$1])) }
        return sum == stated
    }

    public init(_ handle: FileHandle, limits: Limits) throws {
        let end = try FileAccess.regularFileSize(handle)
        var places: [String: Int] = [:]
        var position: Int64 = 0
        var (longName, longTarget, extended): (String?, String?, [String: String]) = (nil, nil, [:])
        var headers = 0
        while position < end {
            try Task.checkCancellation()
            let header = [UInt8](try FileAccess.read(handle, at: position, count: Self.block))
            // Two empty blocks mark the end. One is enough here.
            if header.allSatisfy({ $0 == 0 }) { break }
            guard Self.isHeader(Data(header)), let size = Self.number(header[124..<136]) else { throw CodedError(.inputDamaged) }
            headers += 1
            guard headers <= limits.archiveEntries * 3 else { throw CodedError(.inputTooLarge) }
            position += Int64(Self.block)
            let kind = header[156]
            var length = size
            if !"LKxgX".utf8.contains(kind), let stated = extended["size"] {
                guard let value = Int64(stated) else { throw CodedError(.inputDamaged) }
                length = value
            }
            guard length >= 0, length <= end - position else { throw CodedError(.inputDamaged) }
            let content = position
            position += (length + Int64(Self.block) - 1) / Int64(Self.block) * Int64(Self.block)

            switch kind {
            case UInt8(ascii: "L"), UInt8(ascii: "K"), UInt8(ascii: "x"), UInt8(ascii: "X"):
                guard length <= Self.largestHeader else { throw CodedError(.inputTooLarge) }
                let data = try FileAccess.read(handle, at: content, count: Int(length))
                if kind == UInt8(ascii: "L") { longName = Self.text(data.prefix { $0 != 0 }) }
                if kind == UInt8(ascii: "K") { longTarget = Self.text(data.prefix { $0 != 0 }) }
                if kind == UInt8(ascii: "x") || kind == UInt8(ascii: "X") { extended = try Self.values(data) }
                continue
            // Applies to the whole archive and holds comments in practice.
            case UInt8(ascii: "g"): continue
            // Only parts of the file are stored. Written plainly it would be damaged.
            case UInt8(ascii: "S"): throw CodedError(.conversionUnsupported)
            default: break
            }
            defer { (longName, longTarget, extended) = (nil, nil, [:]) }
            guard !extended.keys.contains(where: { $0.hasPrefix("GNU.sparse") }) else { throw CodedError(.conversionUnsupported) }
            var name = extended["path"] ?? longName ?? Self.name(header)
            if kind == UInt8(ascii: "5") || name.hasSuffix("/") { continue }
            func plain(_ name: String) -> String {
                var name = name
                while name.hasPrefix("./") { name.removeFirst(2) }
                return name
            }
            name = plain(name)
            guard !name.isEmpty else { throw CodedError(.inputArchiveUnsafe) }
            var entry = Entry(path: name, offset: content, byteCount: length)
            if kind == UInt8(ascii: "1") {
                // A second name for a file that came before. Only files of this archive are looked at.
                let target = plain(extended["linkpath"] ?? longTarget ?? Self.text(header[157..<257].prefix { $0 != 0 }))
                guard let first = places[target].map({ entries[$0] }) else { skipped += 1; continue }
                entry = Entry(path: name, offset: first.offset, byteCount: first.byteCount)
            } else if ![0, UInt8(ascii: "0"), UInt8(ascii: "7")].contains(kind) { skipped += 1; continue }
            // A newer version of a file is added behind the old one.
            if let place = places[name] { entries[place] = entry } else {
                guard entries.count < limits.archiveEntries else { throw CodedError(.inputTooLarge) }
                places[name] = entries.count
                entries.append(entry)
            }
        }
        // macOS keeps additional details of "a.txt" in a file "._a.txt" beside it.
        entries.removeAll { entry in
            var parts = entry.path.split(separator: "/").map(String.init)
            guard let last = parts.popLast(), last.hasPrefix("._") else { return false }
            return places[(parts + [String(last.dropFirst(2))]).joined(separator: "/")] != nil
        }
    }

    private static func text(_ bytes: some Collection<UInt8>) -> String {
        String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    private static func name(_ header: [UInt8]) -> String {
        let name = text(header[0..<100].prefix { $0 != 0 })
        // The old GNU version uses the place of the prefix for something else.
        guard header[257..<263].elementsEqual(Array("ustar\0".utf8)) else { return name }
        let prefix = text(header[345..<500].prefix { $0 != 0 })
        return prefix.isEmpty ? name : prefix + "/" + name
    }

    /// Octal digits, or a plain number behind a mark when there is not enough space.
    private static func number(_ field: ArraySlice<UInt8>) -> Int64? {
        guard let first = field.first else { return nil }
        if first == 0x80 {
            guard field.dropFirst().dropLast(8).allSatisfy({ $0 == 0 }), field.suffix(8).first ?? 0xFF < 0x80 else { return nil }
            return field.suffix(8).reduce(0) { $0 << 8 | Int64($1) }
        }
        let digits = field.drop { $0 == 0x20 }.prefix { $0 != 0 && $0 != 0x20 }
        guard digits.allSatisfy({ (0x30...0x37).contains($0) }), digits.count <= 20 else { return nil }
        return digits.reduce(0) { $0 << 3 | Int64($1 - 0x30) }
    }

    /// Lines of the form "length key=value".
    private static func values(_ data: Data) throws -> [String: String] {
        var result: [String: String] = [:]
        var rest = data[...]
        while let first = rest.first, first != 0 {
            guard let space = rest.firstIndex(of: 0x20), space - rest.startIndex <= 10,
                  let length = Int(String(decoding: rest[rest.startIndex..<space], as: UTF8.self)),
                  length > space - rest.startIndex + 1, length <= rest.count else { throw CodedError(.inputDamaged) }
            let line = rest[(space + 1)..<(rest.startIndex + length)].dropLast()
            guard let equal = line.firstIndex(of: UInt8(ascii: "=")) else { throw CodedError(.inputDamaged) }
            result[text(line[line.startIndex..<equal])] = text(line[(equal + 1)...])
            rest = rest.dropFirst(length)
        }
        return result
    }

    public static func copy(_ entry: Entry, from handle: FileHandle, to target: FileHandle?, progress: (Int) -> Void) throws {
        var last: Int64 = 0
        let count = try FileAccess.copy(
            from: handle, range: entry.offset..<entry.offset + entry.byteCount, to: target, maximumBytes: entry.byteCount,
            tooLarge: .inputArchiveUnsafe, writeFailure: .tempFolderFailed) {
                progress(Int($0 - last))
                last = $0
            }
        guard count == entry.byteCount else { throw CodedError(.inputDamaged) }
    }

    // MARK: Writing

    /// The header of one file. Long names and other alphabets stand in a header of their own before it.
    public static func header(_ path: String, _ byteCount: Int64, modified: Int64) -> Data {
        var result = Data()
        let isShort = path.utf8.count <= 100 && path.utf8.allSatisfy { $0 < 0x80 }
        let isSmall = byteCount < 1 << 33
        if !isShort || !isSmall {
            func line(_ key: String, _ value: String) -> Data {
                let rest = " \(key)=\(value)\n".utf8.count
                // The length counts its own digits too.
                var length = rest + String(rest).count
                if rest + String(length).count != length { length = rest + String(length).count }
                return Data("\(length) \(key)=\(value)\n".utf8)
            }
            let content = (isShort ? Data() : line("path", path)) + (isSmall ? Data() : line("size", String(byteCount)))
            result += plain("PaxHeader", Int64(content.count), modified, kind: "x") + content + padding(Int64(content.count))
        }
        let name = isShort ? path : String(path.unicodeScalars.map { $0.isASCII ? Character($0) : "_" }.suffix(100))
        return result + plain(name, isSmall ? byteCount : 0, modified, kind: "0")
    }

    public static func padding(_ byteCount: Int64) -> Data { Data(count: (block - Int(byteCount % Int64(block))) % block) }
    public static var ending: Data { Data(count: 2 * block) }

    private static func plain(_ name: String, _ byteCount: Int64, _ modified: Int64, kind: String) -> Data {
        func field(_ text: String, _ length: Int) -> Data { Data(text.utf8) + Data(count: length - text.utf8.count) }
        func octal(_ value: Int64, _ length: Int) -> Data {
            let digits = String(max(value, 0), radix: 8)
            return field(String(repeating: "0", count: max(0, length - 1 - digits.count)) + digits, length)
        }
        let start = field(name, 100) + octal(0o644, 8) + octal(0, 8) + octal(0, 8) + octal(byteCount, 12) + octal(modified, 12)
        let end = field(kind, 1) + Data(count: 100) + field("ustar", 6) + Data("00".utf8) + Data(count: 247)
        let sum = (start + end).reduce(Int64(8 * 32)) { $0 + Int64($1) }
        return start + field(String(octal(sum, 7).dropLast().map { Character(Unicode.Scalar($0)) }), 7) + Data([0x20]) + end
    }
}
