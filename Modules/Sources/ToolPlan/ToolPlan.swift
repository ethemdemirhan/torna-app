import Observability

public enum Compression: Sendable, Codable, Equatable {
    case quality(Double)
    case targetBytes(Int64)
}

public enum MetadataField: String, Sendable, Codable, CaseIterable, CodingKeyRepresentable {
    case title, author, description, copyright, keywords
}

public struct MetadataChange: Sendable, Codable, Equatable {
    /// Removes everything that is not needed to show the file correctly.
    public var removesAll = false
    public var removesLocation = false
    /// An empty text removes the field. Fields that are not listed stay as they are.
    public var values: [MetadataField: String] = [:]

    public init(removesAll: Bool = false, removesLocation: Bool = false, values: [MetadataField: String] = [:]) {
        self.removesAll = removesAll
        self.removesLocation = removesLocation
        self.values = values
    }
}

public struct ImageEdit: Sendable, Codable, Equatable {
    /// Longer side of the result in pixels. Nil keeps the size.
    public var longerSide: Int?
    /// Clockwise.
    public var quarterTurns = 0
    public var flipsHorizontally = false
    public var flipsVertically = false
    /// Each from -1 to 1, where 0 changes nothing.
    public var exposure = 0.0
    public var contrast = 0.0
    public var saturation = 0.0
    public var warmth = 0.0

    public init() {}
}

public struct Annotation: Sendable, Codable, Equatable {
    public enum Shape: Sendable, Codable, Equatable {
        case rectangle(UnitRect), ellipse(UnitRect), highlight(UnitRect)
        case arrow(from: UnitPoint2D, to: UnitPoint2D)
        case line([UnitPoint2D])
        /// `size` is the letter height as a fraction of the picture height.
        case text(String, at: UnitPoint2D, size: Double)
    }

    public var shape: Shape
    public var color: PlanColor
    /// Fraction of the longer side of the picture.
    public var lineWidth: Double

    public init(shape: Shape, color: PlanColor, lineWidth: Double) {
        self.shape = shape
        self.color = color
        self.lineWidth = lineWidth
    }
}

public struct FrameStyle: Sendable, Codable, Equatable {
    /// Fractions of the shorter side of the picture.
    public var width: Double
    public var cornerRadius: Double
    public var color: PlanColor

    public init(width: Double, cornerRadius: Double, color: PlanColor) {
        self.width = width
        self.cornerRadius = cornerRadius
        self.color = color
    }
}

public struct CollageStyle: Sendable, Codable, Equatable {
    public var columns: Int
    /// Fraction of one cell.
    public var spacing: Double
    public var background: PlanColor

    public init(columns: Int, spacing: Double, background: PlanColor) {
        self.columns = columns
        self.spacing = spacing
        self.background = background
    }
}

public struct Redaction: Sendable, Codable, Equatable {
    /// Only `solid` is certain. The others keep traces of what was there.
    public enum Style: String, Sendable, Codable, CaseIterable { case solid, pixelate, blur }
    public var area: UnitRect
    public var style: Style

    public init(area: UnitRect, style: Style = .solid) {
        self.area = area
        self.style = style
    }
}

public enum PagePaper: String, Sendable, Codable, CaseIterable { case fitImage, a4, letter }

public enum PDFSplit: Sendable, Codable, Equatable {
    case every(Int)
    /// Page numbers start at 1. Each range becomes one file.
    case ranges([ClosedRange<Int>])
}

public struct PagePlan: Sendable, Codable, Equatable {
    /// Page number in the source, starting at 1.
    public var number: Int
    /// Clockwise, added to the rotation the page already has.
    public var quarterTurns: Int

    public init(number: Int, quarterTurns: Int = 0) {
        self.number = number
        self.quarterTurns = quarterTurns
    }
}

/// Everything a tool needs to know. The service validates it again, because it trusts no message.
public enum ToolPlan: Sendable, Codable, Equatable {
    case compress(Compression)
    case readMetadata
    case writeMetadata(MetadataChange)
    case edit(ImageEdit)
    case crop(UnitRect)
    case annotate([Annotation])
    case frame(FrameStyle)
    case collage(CollageStyle)
    case redact([Redaction])
    case imagesToPDF(PagePaper)
    case merge
    case split(PDFSplit)
    case organize([PagePlan])
    case extractArchive
    case readQR
    case trim(TimeSpan)
    /// 2 plays twice as fast.
    case speed(Double)
    case join
    /// Seconds at which a movie is cut.
    case splitMedia([Double])
    case snapshot(Double)
    case mute
    /// Loudness of the result in LUFS.
    case normalize(Double)
    case channels(ChannelChange)
    case redactMedia(MediaRedaction)
    case audioToVideo(SoundPicture)
    /// Length and size for the editor of this tool. Writes nothing.
    case inspectMedia(Tool)

    public static let speeds = 0.25...4.0
    public static let loudness = -30.0 ... -9.0
    public static let maximumParts = 100
    public static let maximumMarks = 500
    public static let maximumPoints = 5_000
    public static let maximumTextLength = 2_000
    public static let maximumPages = 2_000
    public static let maximumSide = 30_000

    public var tool: Tool {
        switch self {
        case .compress: .compress
        case .readMetadata, .writeMetadata: .metadata
        case .edit: .edit
        case .crop: .crop
        case .annotate: .annotate
        case .frame: .frame
        case .collage: .collage
        case .redact: .redact
        case .imagesToPDF: .imagesToPDF
        case .merge: .merge
        case .split: .split
        case .organize: .organize
        case .extractArchive: .extractArchive
        case .readQR: .readQR
        case .trim: .trim
        case .speed: .speed
        case .join: .join
        case .splitMedia: .split
        case .snapshot: .snapshot
        case .mute: .mute
        case .normalize: .normalize
        case .channels: .channels
        case .redactMedia: .redact
        case .audioToVideo: .audioToVideo
        case .inspectMedia(let tool): tool
        }
    }

    /// Several files become one result. All other tools handle one file per job.
    public var joinsFiles: Bool {
        switch self {
        case .collage, .imagesToPDF, .merge, .join: true
        default: false
        }
    }

    public func validate() throws {
        let isValid = switch self {
        case .compress(.quality(let quality)): (0.05...1).contains(quality)
        case .compress(.targetBytes(let bytes)): (1_000...10_000_000_000).contains(bytes)
        case .writeMetadata(let change): change.values.values.allSatisfy { $0.count <= Self.maximumTextLength }
        case .edit(let edit):
            edit.longerSide.map { (1...Self.maximumSide).contains($0) } ?? true && (0...3).contains(edit.quarterTurns)
                && [edit.exposure, edit.contrast, edit.saturation, edit.warmth].allSatisfy { (-1...1).contains($0) }
        case .crop(let area): area.isValid
        case .annotate(let marks): (1...Self.maximumMarks).contains(marks.count) && marks.allSatisfy(\.isValid)
        case .frame(let style):
            (0...0.5).contains(style.width) && (0...0.5).contains(style.cornerRadius) && style.color.isValid
        case .collage(let style):
            (1...20).contains(style.columns) && (0...0.5).contains(style.spacing) && style.background.isValid
        case .redact(let areas): (1...Self.maximumMarks).contains(areas.count) && areas.allSatisfy(\.area.isValid)
        case .split(.every(let count)): (1...Self.maximumPages).contains(count)
        case .split(.ranges(let ranges)):
            (1...Self.maximumPages).contains(ranges.count)
                && ranges.allSatisfy { $0.lowerBound >= 1 && $0.upperBound <= Self.maximumPages }
        case .organize(let pages):
            (1...Self.maximumPages).contains(pages.count)
                && pages.allSatisfy { (1...Self.maximumPages).contains($0.number) && (0...3).contains($0.quarterTurns) }
        case .trim(let span): span.isValid
        case .speed(let factor): Self.speeds.contains(factor)
        case .splitMedia(let cuts):
            (1..<Self.maximumParts).contains(cuts.count)
                && TimelineEdit.parts(cuts, seconds: .infinity).dropLast().allSatisfy(\.isValid)
        case .snapshot(let time): (0...TimeSpan.maximumSeconds).contains(time)
        case .normalize(let level): Self.loudness.contains(level)
        case .redactMedia(let redaction): redaction.isValid
        case .audioToVideo(let picture): picture.background.isValid && picture.wave.isValid
        case .readMetadata, .imagesToPDF, .merge, .extractArchive, .readQR, .join, .mute, .channels, .inspectMedia: true
        }
        guard isValid else { throw CodedError(.toolPlanInvalid) }
    }
}

private extension Annotation {
    var isValid: Bool {
        guard color.isValid, (0...0.2).contains(lineWidth) else { return false }
        return switch shape {
        case .rectangle(let area), .ellipse(let area), .highlight(let area): area.isValid
        case .arrow(let start, let end): start.isValid && end.isValid
        case .line(let points): (2...ToolPlan.maximumPoints).contains(points.count) && points.allSatisfy(\.isValid)
        case .text(let text, let point, let size):
            !text.isEmpty && text.count <= ToolPlan.maximumTextLength && point.isValid && size > 0 && size <= 1
        }
    }
}
