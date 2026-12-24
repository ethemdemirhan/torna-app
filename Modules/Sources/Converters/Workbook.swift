import FileSecurity
import Foundation
import Observability

enum CellStyle { case general, percent, date, time, dateTime }

/// Dates are numbers, as in every spreadsheet: days since the end of 1899.
enum Cell: Equatable {
    case empty, text(String), number(Double, CellStyle), flag(Bool)

    static func clean(_ text: String) -> Cell {
        let text = PlainText.clean(text)
        return text.isEmpty ? .empty : .text(text)
    }

    /// The same in every language, so that programs can read it again.
    var plainText: String {
        switch self {
        case .empty: ""
        case .text(let text): text
        case .flag(let isOn): isOn ? "TRUE" : "FALSE"
        case .number(let value, let style):
            switch style {
            case .general: Self.digits(value)
            case .percent: Self.digits(value * 100) + "%"
            case .date, .time, .dateTime: CellDate.text(value, style) ?? Self.digits(value)
            }
        }
    }

    static func digits(_ value: Double) -> String {
        abs(value) < 1e15 && value == value.rounded() ? String(Int64(value)) : String(format: "%.15g", value)
    }

    /// Numbers of a text file become real numbers, but only when nothing gets lost: "007", "+90" and long codes stay texts.
    var recognized: Cell {
        guard case .text(let text) = self, text.utf8.count <= 16, text.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?/) != nil,
              text.filter(\.isNumber).count <= 15, let value = Double(text) else { return self }
        return .number(value, .general)
    }
}

struct Sheet: Equatable {
    var name: String
    var rows: [[Cell]] = []
    var isEmpty: Bool { rows.allSatisfy { $0.allSatisfy { $0 == .empty } } }
    var filledCells: Int { rows.reduce(0) { $0 + $1.count { $0 != .empty } } }
}

struct Workbook {
    var sheets: [Sheet] = []
    var notices: [ConversionNotice] = []
}

/// Collects cells in any order. A few bytes can name a cell far away, so the area is limited, not the number of cells.
struct SheetGrid {
    static let maximumRows = 1_048_576
    static let maximumColumns = 16_384
    private(set) var rows: [[Cell]] = []
    /// What the next sheet may use, because the limit is for the whole file.
    private(set) var free: Int

    init(limit: Int) { free = limit }

    mutating func set(_ row: Int, _ column: Int, _ cell: Cell) throws {
        guard cell != .empty else { return }
        guard (0..<Self.maximumRows).contains(row), (0..<Self.maximumColumns).contains(column) else { throw CodedError(.inputDamaged) }
        if row >= rows.count {
            free -= row + 1 - rows.count
            guard free >= 0 else { throw CodedError(.inputTooLarge) }
            rows += Array(repeating: [], count: row + 1 - rows.count)
        }
        let missing = column + 1 - rows[row].count
        if missing > 0 {
            free -= missing
            guard free >= 0 else { throw CodedError(.inputTooLarge) }
            rows[row] += Array(repeating: .empty, count: missing)
        }
        rows[row][column] = cell
    }
}

enum CellDate {
    /// Nil for numbers that are no date, such as negative ones.
    static func text(_ serial: Double, _ style: CellStyle) -> String? {
        guard serial.isFinite, serial >= 0, serial < 2_958_466 else { return nil }
        var seconds = Int((serial * 86_400).rounded())
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        func clock(_ seconds: Int) -> String { "\(two(seconds / 3_600)):\(two(seconds / 60 % 60)):\(two(seconds % 60))" }
        if style == .time { return clock(seconds) }
        let days = seconds / 86_400
        seconds %= 86_400
        // Spreadsheets believe that 1900 was a leap year. Before March 1900 their numbers are one too high.
        let (year, month, day) = civil(days >= 61 ? days : days + 1)
        let date = "\(year)-\(two(month))-\(two(day))"
        return style == .date ? date : "\(date) \(clock(seconds))"
    }

    /// "2026-12-23", optionally followed by "T10:20:30".
    static func serial(_ text: String) -> (value: Double, style: CellStyle)? {
        guard let match = text.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[T ]([0-9]{2}):([0-9]{2})(?::([0-9]{2}(?:\.[0-9]+)?))?Z?)?/),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3), (1...12).contains(month), (1...31).contains(day),
              year >= 1900 else { return nil }
        var days = Double(number(year, month, day))
        if days < 61 { days -= 1 }
        guard let hour = match.4.flatMap({ Double($0) }), let minute = match.5.flatMap({ Double($0) }) else { return (days, .date) }
        let seconds = match.6.flatMap { Double($0) } ?? 0
        return (days + (hour * 3_600 + minute * 60 + seconds) / 86_400, .dateTime)
    }

    /// "PT10H20M30S".
    static func duration(_ text: String) -> Double? {
        guard let match = text.wholeMatch(of: /PT(?:([0-9]{1,7})H)?(?:([0-9]{1,7})M)?(?:([0-9]{1,7}(?:[.,][0-9]+)?)S)?/) else { return nil }
        let hours = match.1.flatMap { Double($0) } ?? 0, minutes = match.2.flatMap { Double($0) } ?? 0
        let seconds = match.3.flatMap { Double($0.replacing(",", with: ".")) } ?? 0
        return (hours * 3_600 + minutes * 60 + seconds) / 86_400
    }

    /// What a number format of a spreadsheet shows.
    static func style(_ format: String) -> CellStyle {
        var plain = ""
        var rest = Substring(format.split(separator: ";").first ?? "")
        while let character = rest.popFirst() {
            switch character {
            case "\"": rest = rest.drop { $0 != "\"" }.dropFirst()
            case "\\", "_", "*": rest = rest.dropFirst()
            case "[":
                // Only [h], [mm] and the like are times. The others are colors and languages.
                let inside = rest.prefix { $0 != "]" }.lowercased()
                rest = rest.drop { $0 != "]" }.dropFirst()
                if !inside.isEmpty, inside.allSatisfy({ "hms".contains($0) }) { plain += inside }
            default: plain += character.lowercased()
            }
        }
        if plain.contains("general") { return .general }
        let hasDate = plain.contains("y") || plain.contains("d"), hasTime = plain.contains("h") || plain.contains("s")
        if hasDate || hasTime { return hasDate && hasTime ? .dateTime : hasDate ? .date : .time }
        return plain.contains("mmm") ? .date : plain.contains("%") ? .percent : .general
    }

    static func style(number: Int) -> CellStyle? {
        switch number {
        case 14...17, 27...31, 36, 50...58: .date
        case 18...21, 32...35, 45...47: .time
        case 22: .dateTime
        case 9, 10: .percent
        case 0..<164: .general
        default: nil
        }
    }

    /// Days since 30 December 1899, by the well-known arithmetic with years that start in March.
    private static func number(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let year = month <= 2 ? year - 1 : year
        let era = year / 400, yearOfEra = year - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 693_899
    }

    private static func civil(_ number: Int) -> (Int, Int, Int) {
        let days = number + 693_899
        let era = days / 146_097, dayOfEra = days % 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let part = (5 * dayOfYear + 2) / 153
        let month = part < 10 ? part + 3 : part - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * part + 2) / 5 + 1)
    }
}
