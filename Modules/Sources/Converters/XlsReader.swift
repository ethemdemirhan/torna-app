import FileSecurity
import Foundation
import Observability

/// Reads the values of spreadsheets from Excel 97 to 2003. Formulas, macros and charts are never touched.
struct XlsReader {
    private struct Record {
        let kind: Int
        /// The record and those that continue it.
        var parts: [Data]
    }

    private static let errors = [0x00: "#NULL!", 0x07: "#DIV/0!", 0x0F: "#VALUE!", 0x17: "#REF!", 0x1D: "#NAME?", 0x24: "#NUM!", 0x2A: "#N/A"]
    private let stream: Data
    private var strings: [String] = []
    private var formats: [Int: String] = [:]
    private var looks: [Int] = []
    private var startsIn1904 = false
    private var isSimplified = false
    private var hasDropped = false
    /// Sheets do not overlap, so no record is ever needed twice.
    private var freeRecords: Int
    private var freeCells: Int

    static func read(_ url: URL, limits: Limits) throws -> Workbook {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let file = try CompoundFile(handle, limits: limits)
        guard let stream = try file.read("Workbook") else {
            // Excel 5 and 95 used another name and another way to write text.
            throw CodedError(file.contains("Book") ? .inputTypeUnsupported : .inputTypeMismatch)
        }
        var reader = XlsReader(stream: stream, limits: limits)
        return try reader.read()
    }

    private init(stream: Data, limits: Limits) {
        self.stream = stream
        (freeRecords, freeCells) = (stream.count / 4, limits.tableCells)
    }

    private mutating func read() throws -> Workbook {
        var sheets: [(name: String, offset: Int)] = []
        guard stream.number(0, 2) == 0x809, let version = stream.number(4, 2) else { throw CodedError(.inputDamaged) }
        guard version == 0x600 else { throw CodedError(.inputTypeUnsupported) }
        var free = freeRecords
        try Self.records(stream, from: 0, &free) { record in
            var data = Parts(record.parts)
            switch record.kind {
            case 0x2F: throw CodedError(.inputProtected)
            case 0x22: startsIn1904 = data.number(2) == 1
            case 0x85:
                guard let offset = data.number(4), data.number(1) != nil, let kind = data.number(1), let length = data.number(1),
                      let name = data.text(length) else { throw CodedError(.inputDamaged) }
                if kind == 0 { sheets.append((name, offset)) } else { hasDropped = true }
            case 0x41E:
                guard let id = data.number(2), let length = data.number(2), let text = data.text(length) else { throw CodedError(.inputDamaged) }
                formats[id] = text
            case 0xE0:
                guard data.number(2) != nil, let format = data.number(2) else { throw CodedError(.inputDamaged) }
                looks.append(format)
            case 0xFC:
                guard data.number(4) != nil, let count = data.number(4) else { throw CodedError(.inputDamaged) }
                for _ in 0..<count {
                    guard let length = data.number(2), let text = data.text(length, isRich: true) else { throw CodedError(.inputDamaged) }
                    strings.append(text)
                }
            default: break
            }
        }
        var result = Workbook()
        for sheet in sheets { result.sheets.append(Sheet(name: PlainText.clean(sheet.name), rows: try rows(at: sheet.offset))) }
        if hasDropped { result.notices.append(.contentDropped) }
        if isSimplified { result.notices.append(.cellsSimplified) }
        return result
    }

    private mutating func rows(at offset: Int) throws -> [[Cell]] {
        var grid = SheetGrid(limit: freeCells)
        var waiting: (row: Int, column: Int)?
        var count = 0
        var free = freeRecords
        try Self.records(stream, from: offset, &free) { record in
            count += 1
            if count % 10_000 == 0 { try Task.checkCancellation() }
            var data = Parts(record.parts)
            if record.kind == 0x207, let place = waiting {
                guard let length = data.number(2), let text = data.text(length) else { throw CodedError(.inputDamaged) }
                try grid.set(place.row, place.column, .clean(text))
                waiting = nil
                return
            }
            if [0x5D, 0xEC, 0x1C].contains(record.kind) { hasDropped = true }
            if record.kind == 0xE5 { isSimplified = true }
            guard [0xFD, 0x203, 0x27E, 0xBD, 0x205, 0x06, 0x204].contains(record.kind) else { return }
            guard let row = data.number(2), let column = data.number(2) else { throw CodedError(.inputDamaged) }
            if record.kind == 0xBD {
                // Pairs of a look and a number, then the last column.
                for index in 0..<max(0, (record.parts[0].count - 6) / 6) {
                    guard let look = data.number(2), let value = data.number(4) else { throw CodedError(.inputDamaged) }
                    try grid.set(row, column + index, number(Self.short(value), look))
                }
                return
            }
            guard let look = data.number(2) else { throw CodedError(.inputDamaged) }
            switch record.kind {
            case 0xFD:
                guard let index = data.number(4), strings.indices.contains(index) else { throw CodedError(.inputDamaged) }
                try grid.set(row, column, .clean(strings[index]))
            case 0x204:
                guard let length = data.number(2), let text = data.text(length) else { throw CodedError(.inputDamaged) }
                try grid.set(row, column, .clean(text))
            case 0x203:
                guard let bits = data.bits() else { throw CodedError(.inputDamaged) }
                try grid.set(row, column, number(Double(bitPattern: bits), look))
            case 0x27E:
                guard let value = data.number(4) else { throw CodedError(.inputDamaged) }
                try grid.set(row, column, number(Self.short(value), look))
            case 0x205:
                guard let value = data.number(1), let isError = data.number(1) else { throw CodedError(.inputDamaged) }
                try grid.set(row, column, isError == 1 ? .text(Self.errors[value] ?? "#N/A") : .flag(value == 1))
            default:
                isSimplified = true
                guard let bits = data.bits() else { throw CodedError(.inputDamaged) }
                // Results that are no number are marked by the highest 16 bits.
                guard bits >> 48 == 0xFFFF else { return try grid.set(row, column, number(Double(bitPattern: bits), look)) }
                let value = Int(bits >> 16 & 0xFF)
                switch bits & 0xFF {
                case 0: waiting = (row, column)
                case 1: try grid.set(row, column, .flag(value == 1))
                case 2: try grid.set(row, column, .text(Self.errors[value] ?? "#N/A"))
                default: break
                }
            }
        }
        (freeCells, freeRecords) = (grid.free, free)
        return grid.rows
    }

    private mutating func number(_ value: Double, _ look: Int) throws -> Cell {
        guard value.isFinite else { throw CodedError(.inputDamaged) }
        let format = looks.indices.contains(look) ? looks[look] : 0
        let style = formats[format].map(CellDate.style) ?? CellDate.style(number: format) ?? .general
        if format != 0, style == .general { isSimplified = true }
        return .number(value + (startsIn1904 && [.date, .dateTime].contains(style) ? 1_462 : 0), style)
    }

    /// Two flags and a number of 30 bits: a whole number, or the upper half of a floating point number.
    private static func short(_ value: Int) -> Double {
        let bits = UInt32(truncatingIfNeeded: value)
        let number = bits & 2 != 0 ? Double(Int32(bitPattern: bits) >> 2) : Double(bitPattern: UInt64(bits & ~3) << 32)
        return bits & 1 != 0 ? number / 100 : number
    }

    /// Goes to the end of one part of the stream. Charts inside a sheet are parts of their own and are skipped.
    private static func records(_ stream: Data, from offset: Int, _ free: inout Int, _ body: (Record) throws -> Void) throws {
        var (position, depth) = (offset, 0)
        var last: Record?
        func finish() throws {
            if let record = last { try body(record) }
            last = nil
        }
        while let kind = stream.number(position, 2), let length = stream.number(position + 2, 2) {
            guard position + 4 + length <= stream.count else { throw CodedError(.inputDamaged) }
            free -= 1
            guard free >= 0 else { throw CodedError(.inputArchiveUnsafe) }
            let start = stream.startIndex + position + 4
            let data = stream[start..<start + length]
            position += 4 + length
            if kind == 0x3C { last?.parts.append(data); continue }
            try finish()
            switch kind {
            case 0x809: depth += 1
            case 0x0A:
                depth -= 1
                if depth <= 0 { return }
            default: if depth == 1 { last = Record(kind: kind, parts: [data]) }
            }
        }
        throw CodedError(.inputDamaged)
    }

    /// Reads across the borders of continued records. A text that is cut by a border starts again with its flags.
    private struct Parts {
        private let parts: [Data]
        private var part = 0
        private var position = 0

        init(_ parts: [Data]) { self.parts = parts }

        private mutating func byte() -> UInt8? {
            while part < parts.count, position >= parts[part].count { (part, position) = (part + 1, 0) }
            guard part < parts.count else { return nil }
            defer { position += 1 }
            return parts[part][parts[part].startIndex + position]
        }

        mutating func number(_ length: Int) -> Int? {
            var result = 0
            for index in 0..<length {
                guard let byte = byte() else { return nil }
                result |= Int(byte) << (8 * index)
            }
            return result
        }

        mutating func bits() -> UInt64? {
            guard let low = number(4), let high = number(4) else { return nil }
            return UInt64(low) | UInt64(high) << 32
        }

        private mutating func skip(_ count: Int) -> Bool {
            var rest = count
            while rest > 0 {
                guard part < parts.count else { return false }
                let step = min(rest, parts[part].count - position)
                (position, rest) = (position + step, rest - step)
                if rest > 0 { (part, position) = (part + 1, 0) }
            }
            return true
        }

        mutating func text(_ length: Int, isRich: Bool = false) -> String? {
            guard let flags = number(1) else { return nil }
            var runs = 0, extra = 0
            if isRich, flags & 8 != 0 { guard let count = number(2) else { return nil }; runs = count }
            if isRich, flags & 4 != 0 { guard let count = number(4) else { return nil }; extra = count }
            var isWide = flags & 1 != 0
            var units: [UInt16] = []
            while units.count < length {
                if part < parts.count, position >= parts[part].count {
                    (part, position) = (part + 1, 0)
                    guard let flags = number(1) else { return nil }
                    isWide = flags & 1 != 0
                }
                guard let unit = number(isWide ? 2 : 1) else { return nil }
                units.append(UInt16(unit))
            }
            guard skip(runs * 4 + extra) else { return nil }
            return String(decoding: units, as: UTF16.self)
        }
    }
}
