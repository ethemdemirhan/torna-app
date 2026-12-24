import Foundation

/// A part of a movie or sound, in seconds from its start.
public struct TimeSpan: Sendable, Codable, Equatable {
    /// Shorter results are not playable everywhere.
    public static let minimumSeconds = 0.1
    public static let maximumSeconds = 21_600.0
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var seconds: Double { end - start }
    var isValid: Bool {
        // Room for rounding. NaN fails every comparison.
        start >= 0 && end - start >= Self.minimumSeconds - 1e-6 && end <= Self.maximumSeconds + 1
    }
}

public struct TimedRedaction: Sendable, Codable, Equatable {
    public var redaction: Redaction
    public var span: TimeSpan

    public init(_ redaction: Redaction, during span: TimeSpan) {
        self.redaction = redaction
        self.span = span
    }
}

public struct MediaRedaction: Sendable, Codable, Equatable {
    public var areas: [TimedRedaction]
    /// The sound is replaced by silence here.
    public var silences: [TimeSpan]

    public init(areas: [TimedRedaction] = [], silences: [TimeSpan] = []) {
        self.areas = areas
        self.silences = silences
    }

    var isValid: Bool {
        (1...ToolPlan.maximumMarks).contains(areas.count + silences.count)
            && areas.allSatisfy { $0.redaction.area.isValid && $0.span.isValid } && silences.allSatisfy(\.isValid)
    }
}

public enum ChannelChange: String, Sendable, Codable, CaseIterable {
    /// Both sides mixed into one channel.
    case mono
    /// Only one side, as a single channel.
    case left, right
    case swap
}

/// The picture of a movie that is made from sound: its waveform.
public struct SoundPicture: Sendable, Codable, Equatable {
    public var background: PlanColor
    public var wave: PlanColor

    public init(background: PlanColor, wave: PlanColor) {
        self.background = background
        self.wave = wave
    }
}

/// What an editor has to know before it can show a timeline.
public struct MediaFacts: Sendable, Codable, Equatable {
    public var seconds: Double
    /// Upright size in pixels. Zero for sound without a picture.
    public var width: Int
    public var height: Int
    public var hasSound: Bool
    public var framesPerSecond: Double

    public init(seconds: Double, width: Int, height: Int, hasSound: Bool, framesPerSecond: Double) {
        self.seconds = seconds
        self.width = width
        self.height = height
        self.hasSound = hasSound
        self.framesPerSecond = framesPerSecond
    }

    var isValid: Bool {
        seconds > 0 && seconds <= TimeSpan.maximumSeconds + 1 && (0...ToolPlan.maximumSide).contains(width)
            && (0...ToolPlan.maximumSide).contains(height) && (width == 0) == (height == 0)
            && framesPerSecond >= 0 && framesPerSecond <= 1_000
    }
}

/// Times as people write them: `1:02:03.45`, `2:03.4` or `3.4`. Both decimal marks are read.
public enum TimeText {
    public static func string(_ seconds: Double) -> String {
        let hundredths = Int((max(0, seconds.isFinite ? seconds : 0) * 100).rounded())
        func two(_ value: Int) -> String { value < 10 ? "0\(value)" : String(value) }
        let (minutes, rest) = (hundredths / 6_000, hundredths % 6_000)
        let tail = "\(two(rest / 100)).\(two(rest % 100))"
        return minutes >= 60 ? "\(minutes / 60):\(two(minutes % 60)):\(tail)" : "\(minutes):\(tail)"
    }

    public static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).replacing(",", with: ".")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            let isLast = index == parts.count - 1
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && ($0.isNumber || isLast && $0 == ".") }), let value = Double(part)
            else { return nil }
            total = total * 60 + value
        }
        return total <= TimeSpan.maximumSeconds ? total : nil
    }
}

/// The changes a timeline makes to a draft, without any interface.
public enum TimelineEdit {
    /// Moves one end and keeps the span valid.
    public static func setStart(_ start: Double, of span: TimeSpan, seconds: Double) -> TimeSpan {
        TimeSpan(start: min(max(0, start), max(0, span.end - TimeSpan.minimumSeconds)), end: span.end)
    }

    public static func setEnd(_ end: Double, of span: TimeSpan, seconds: Double) -> TimeSpan {
        TimeSpan(start: span.start, end: max(min(end, seconds), min(seconds, span.start + TimeSpan.minimumSeconds)))
    }

    /// Cuts that are too close to each other or to the ends would leave unplayable parts.
    public static func adding(_ cut: Double, to cuts: [Double], seconds: Double) -> [Double] {
        let borders = [0, seconds] + cuts
        guard cuts.count + 1 < ToolPlan.maximumParts, borders.allSatisfy({ abs($0 - cut) >= TimeSpan.minimumSeconds }),
              cut > 0, cut < seconds else { return cuts }
        return (cuts + [cut]).sorted()
    }

    public static func parts(_ cuts: [Double], seconds: Double) -> [TimeSpan] {
        let borders = [0] + cuts + [seconds]
        return zip(borders, borders.dropFirst()).map { TimeSpan(start: $0, end: $1) }
    }
}
