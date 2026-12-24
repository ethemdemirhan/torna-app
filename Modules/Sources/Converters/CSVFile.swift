import FileSecurity
import Foundation
import Observability

/// Tables as text. CSV separates with commas, but programs in many countries write semicolons.
enum CSVFile {
    static func read(_ url: URL, _ format: FileFormat, limits: Limits) throws -> Workbook {
        var text = Substring(try PlainText.load(url))
        var separator: Character = "\t"
        if format == .csv {
            let first = text.prefix { $0 != "\n" }
            if first.count == 5, first.lowercased().hasPrefix("sep="), let named = first.last {
                separator = named
                text = text.dropFirst(6)
            } else { separator = self.separator(text) }
        }
        return Workbook(sheets: [Sheet(name: "Sheet1", rows: try parse(text, separator, limit: limits.tableCells))])
    }

    /// The candidate that splits the first lines most evenly.
    private static func separator(_ text: Substring) -> Character {
        var counts: [Character: [Int]] = [:]
        let candidates: [Character] = [",", ";", "\t", "|"]
        var current: [Character: Int] = [:]
        var (lines, isQuoted) = (0, false)
        for character in text.prefix(200_000) {
            if character == "\"" { isQuoted.toggle() }
            guard !isQuoted else { continue }
            if character == "\n" {
                if !current.isEmpty || lines == 0 { for candidate in candidates { counts[candidate, default: []].append(current[candidate] ?? 0) } }
                current = [:]
                lines += 1
                if lines == 20 { break }
            } else if candidates.contains(character) { current[character, default: 0] += 1 }
        }
        if counts.isEmpty { for candidate in candidates { counts[candidate] = [current[candidate] ?? 0] } }
        func score(_ candidate: Character) -> (Int, Int) {
            let counts = counts[candidate] ?? []
            let common = counts.first ?? 0
            return common == 0 ? (0, counts.reduce(0, +)) : (counts.count { $0 == common }, common)
        }
        return candidates.max { score($0) < score($1) } ?? ","
    }

    private static func parse(_ text: Substring, _ separator: Character, limit: Int) throws -> [[Cell]] {
        var (rows, row): ([[Cell]], [Cell]) = ([], [])
        var field = ""
        var (isQuoted, wasQuoted, count) = (false, false, 0)
        func endField() throws {
            row.append(field.isEmpty ? .empty : .text(field))
            (field, wasQuoted, count) = ("", false, count + 1)
            guard count <= limit, row.count <= SheetGrid.maximumColumns else { throw CodedError(.inputTooLarge) }
        }
        var position = text.startIndex
        while position < text.endIndex {
            let character = text[position]
            position = text.index(after: position)
            if isQuoted {
                guard character == "\"" else { field.append(character); continue }
                if position < text.endIndex, text[position] == "\"" {
                    field.append("\"")
                    position = text.index(after: position)
                } else { isQuoted = false }
            } else if character == "\"", field.isEmpty, !wasQuoted { (isQuoted, wasQuoted) = (true, true) } else if character == separator { try endField() } else if character == "\n" {
                if !row.isEmpty || !field.isEmpty { try endField() }
                rows.append(row)
                row = []
                if rows.count % 10_000 == 0 { try Task.checkCancellation() }
                guard rows.count <= limit else { throw CodedError(.inputTooLarge) }
            } else { field.append(character) }
        }
        if !row.isEmpty || !field.isEmpty {
            try endField()
            rows.append(row)
        }
        return rows
    }

    /// With `guards`, texts that a spreadsheet would run as a formula get an apostrophe in front.
    static func write(_ sheet: Sheet, _ format: FileFormat, guards: Bool) -> (data: Data, hasGuarded: Bool) {
        let separator = format == .csv ? "," : "\t"
        var hasGuarded = false
        var result = ""
        for row in sheet.rows {
            var isFirst = true
            for cell in row {
                if !isFirst { result += separator }
                isFirst = false
                var text = cell.plainText
                if guards, case .text = cell, isFormula(text) {
                    text = "'" + text
                    hasGuarded = true
                }
                let needsQuotes = text.contains(separator) || text.contains { "\"\n\t".contains($0) } || text.first == " " || text.last == " "
                result += needsQuotes ? "\"" + text.replacing("\"", with: "\"\"") + "\"" : text
            }
            result += "\n"
        }
        // Some spreadsheets show other letters as garbage without this mark.
        let mark = result.utf8.allSatisfy { $0 < 0x80 } ? Data() : Data([0xEF, 0xBB, 0xBF])
        return (mark + Data(result.utf8), hasGuarded)
    }

    /// "=1+1" or "@SUM(A1)", but not "-5 °C" or "+90 555".
    static func isFormula(_ text: String) -> Bool {
        guard let first = text.first(where: { !$0.isWhitespace }) else { return false }
        return first == "=" || "@+-".contains(first) && text.contains { "(|!".contains($0) }
    }
}
