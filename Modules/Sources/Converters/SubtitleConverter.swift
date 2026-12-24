import FileSecurity
import Foundation
import Observability

/// SRT and VTT. Times, texts and bold, italic or underlined parts are kept.
public struct SubtitleConverter: Converter {
    public var component: LogComponent { .document }

    public init() {}

    public func supports(_ input: FileFormat, to output: FileFormat) -> Bool {
        [.srt, .vtt].contains(input) && FormatCatalog.outputs(for: input).contains(output)
    }

    public func convert(_ job: ConversionJob) async throws -> Conversion {
        let subtitles = try Subtitles.read(PlainText.load(job.input), job.inputFormat)
        guard !subtitles.cues.isEmpty else { throw CodedError(.inputNoText) }
        try TableConverter.save(Data(subtitles.write(job.output).utf8), to: job.outputURL())
        return Conversion(outputs: [job.outputURL()], notices: subtitles.hasDropped ? [.contentDropped] : [])
    }

    public func verify(_ conversion: Conversion, for job: ConversionJob) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        do {
            let expected = try Subtitles.read(PlainText.load(job.input), job.inputFormat).cues
            guard try Subtitles.read(PlainText.load(output), job.output).cues == expected else { throw CodedError(.outputInvalid) }
        } catch { throw CodedError(.outputInvalid) }
    }
}

struct Subtitles {
    enum Piece: Equatable { case text(String), open(String), close(String) }

    struct Cue: Equatable {
        /// Milliseconds.
        let start: Int
        let end: Int
        let pieces: [Piece]
    }

    private(set) var cues: [Cue] = []
    /// Positions, colors, voices, comments or damaged entries.
    private(set) var hasDropped = false

    static func read(_ text: String, _ format: FileFormat) throws -> Subtitles {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if format == .vtt {
            let head = lines.first ?? ""
            guard head == "WEBVTT" || head.hasPrefix("WEBVTT ") || head.hasPrefix("WEBVTT\t") else { throw CodedError(.inputTypeMismatch) }
        }
        var result = Subtitles()
        var index = format == .vtt ? 1 : 0
        var isInBlock = false
        while index < lines.count {
            if index % 10_000 == 0 { try Task.checkCancellation() }
            let line = lines[index]
            index += 1
            guard line.contains("-->") else {
                // Everything else is a number or a name of a cue, a comment or a style.
                if !isInBlock, ["NOTE", "STYLE", "REGION"].contains(where: line.hasPrefix) { result.hasDropped = true }
                isInBlock = !line.allSatisfy(\.isWhitespace)
                continue
            }
            var content: [Substring] = []
            while index < lines.count, !lines[index].allSatisfy(\.isWhitespace), !lines[index].contains("-->") {
                content.append(lines[index])
                index += 1
            }
            // Without an empty line in between, the last line is the number of the next cue.
            if format == .srt, index < lines.count, lines[index].contains("-->"), content.last?.allSatisfy(\.isNumber) == true { content.removeLast() }
            isInBlock = false
            guard let times = times(line) else { result.hasDropped = true; continue }
            if times.hasSettings { result.hasDropped = true }
            let pieces = result.pieces(content.joined(separator: "\n"), format)
            guard pieces.contains(where: { if case .text(let text) = $0 { !text.allSatisfy(\.isWhitespace) } else { false } }) else { continue }
            result.cues.append(Cue(start: times.start, end: times.end, pieces: pieces))
        }
        return result
    }

    private static func times(_ line: Substring) -> (start: Int, end: Int, hasSettings: Bool)? {
        guard let match = line.wholeMatch(
            of: /\s*(?:([0-9]{1,4}):)?([0-9]{1,2}):([0-9]{1,2})[.,]([0-9]{1,3})\s*-->\s*(?:([0-9]{1,4}):)?([0-9]{1,2}):([0-9]{1,2})[.,]([0-9]{1,3})(.*)/)
        else { return nil }
        func time(_ hours: Substring?, _ minutes: Substring, _ seconds: Substring, _ fraction: Substring) -> Int {
            let parts = [hours ?? "0", minutes, seconds].map { Int($0) ?? 0 }
            let milliseconds = Int(fraction + String(repeating: "0", count: 3 - fraction.count)) ?? 0
            return ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * 1_000 + milliseconds
        }
        let start = time(match.1, match.2, match.3, match.4), end = time(match.5, match.6, match.7, match.8)
        guard end >= start else { return nil }
        return (start, end, !match.9.allSatisfy(\.isWhitespace))
    }

    private mutating func pieces(_ text: String, _ format: FileFormat) -> [Piece] {
        var result: [Piece] = []
        var plain = ""
        func flush() {
            let clean = format == .vtt ? Self.unescape(plain) : plain
            if !clean.isEmpty { result.append(.text(clean)) }
            plain = ""
        }
        var rest = Substring(text)
        while let character = rest.first {
            if character == "<", let end = Self.end(of: rest, ">") {
                var inside = rest[..<end].dropFirst()
                let isEnd = inside.first == "/"
                if isEnd { inside = inside.dropFirst() }
                let name = inside.prefix { $0.isASCII && $0.isLetter }.lowercased()
                if ["b", "i", "u"].contains(name) {
                    flush()
                    result.append(isEnd ? .close(name) : .open(name))
                    if inside.count > name.count { hasDropped = true }
                    rest = rest[end...].dropFirst()
                    continue
                }
                // In SRT files a "<" is often just a character.
                if format == .vtt || name == "font" {
                    hasDropped = true
                    rest = rest[end...].dropFirst()
                    continue
                }
            }
            if format == .srt, character == "{", rest.dropFirst().first == "\\", let end = Self.end(of: rest, "}") {
                hasDropped = true
                rest = rest[end...].dropFirst()
                continue
            }
            plain.append(character)
            rest = rest.dropFirst()
        }
        flush()
        return result
    }

    /// Where a part in brackets ends. A second opening bracket ends the search, so no text is searched twice.
    private static func end(of text: Substring, _ mark: Character) -> Substring.Index? {
        guard let open = text.first, let end = text.dropFirst().firstIndex(where: { $0 == mark || $0 == open || $0 == "\n" }), text[end] == mark
        else { return nil }
        return end
    }

    private static let names = [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", "\u{A0}"), ("&lrm;", "\u{200E}"), ("&rlm;", "\u{200F}"), ("&amp;", "&")]

    private static func unescape(_ text: String) -> String { names.reduce(text) { $0.replacing($1.0, with: $1.1) } }

    func write(_ format: FileFormat) -> String {
        var result = format == .vtt ? "WEBVTT\n\n" : ""
        for (index, cue) in cues.enumerated() {
            if format == .srt { result += "\(index + 1)\n" }
            result += "\(Self.time(cue.start, format)) --> \(Self.time(cue.end, format))\n"
            for piece in cue.pieces {
                switch piece {
                case .text(let text):
                    result += format == .vtt
                        ? text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;") : text
                case .open(let name): result += "<\(name)>"
                case .close(let name): result += "</\(name)>"
                }
            }
            result += "\n\n"
        }
        return result
    }

    private static func time(_ value: Int, _ format: FileFormat) -> String {
        func pad(_ number: Int, _ length: Int) -> String {
            let text = String(number)
            return String(repeating: "0", count: max(0, length - text.count)) + text
        }
        let seconds = value / 1_000
        return "\(pad(seconds / 3_600, 2)):\(pad(seconds / 60 % 60, 2)):\(pad(seconds % 60, 2))\(format == .srt ? "," : ".")\(pad(value % 1_000, 3))"
    }
}
