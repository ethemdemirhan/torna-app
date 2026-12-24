/// Turns a mouse drag on the crop area into a new area. Knows nothing about views.
public struct CropDrag: Sendable {
    private enum Part: Equatable {
        case create, move
        /// -1 is the left or top edge, 1 the right or bottom one, 0 leaves that direction alone.
        case edges(x: Int, y: Int)
    }

    public static let minimumSide = 0.01
    private let start: UnitRect
    private let origin: UnitPoint2D
    private let part: Part

    /// `reach` is how far from an edge a click still grabs it, as fractions of the picture.
    public init(_ area: UnitRect, at point: UnitPoint2D, reach: (x: Double, y: Double)) {
        start = area
        origin = point
        let (right, bottom) = (area.x + area.width, area.y + area.height)
        let isNear = (area.x - reach.x...right + reach.x).contains(point.x) && (area.y - reach.y...bottom + reach.y).contains(point.y)
        let x = abs(point.x - area.x) <= reach.x ? -1 : abs(point.x - right) <= reach.x ? 1 : 0
        let y = abs(point.y - area.y) <= reach.y ? -1 : abs(point.y - bottom) <= reach.y ? 1 : 0
        // The full picture has nowhere to move to, so a drag inside it starts a new area.
        part = !isNear ? .create : x != 0 || y != 0 ? .edges(x: x, y: y) : area == .full ? .create : .move
    }

    /// `ratio` is width divided by height, both as fractions of the picture. Nil leaves the shape free.
    public func area(to point: UnitPoint2D, ratio: Double? = nil) -> UnitRect {
        let point = UnitPoint2D(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        switch part {
        case .move:
            return UnitRect(
                x: min(max(start.x + point.x - origin.x, 0), 1 - start.width),
                y: min(max(start.y + point.y - origin.y, 0), 1 - start.height), width: start.width, height: start.height)
        case .create:
            return span(from: origin, x: point.x, y: point.y, ratio)
        case .edges(let x, let y):
            // The opposite corner stays where it is.
            let anchor = UnitPoint2D(x: x < 0 ? start.x + start.width : start.x, y: y < 0 ? start.y + start.height : start.y)
            let horizontal = x == 0 ? start.x + start.width : point.x
            let vertical = y == 0 ? start.y + start.height : point.y
            guard let ratio, x == 0 || y == 0 else { return span(from: anchor, x: horizontal, y: vertical, ratio) }
            // One edge moves, and the other direction follows it.
            return x != 0 ? span(from: anchor, x: horizontal, y: anchor.y + abs(horizontal - anchor.x) / ratio, ratio)
                : span(from: anchor, x: anchor.x + abs(vertical - anchor.y) * ratio, y: vertical, ratio)
        }
    }

    private func span(from anchor: UnitPoint2D, x: Double, y: Double, _ ratio: Double?) -> UnitRect {
        let anchor = UnitPoint2D(x: min(max(anchor.x, 0), 1), y: min(max(anchor.y, 0), 1))
        let (isLeft, isUp) = (x < anchor.x, y < anchor.y)
        let room = (width: isLeft ? anchor.x : 1 - anchor.x, height: isUp ? anchor.y : 1 - anchor.y)
        var width = min(max(abs(x - anchor.x), Self.minimumSide), max(room.width, Self.minimumSide))
        var height = min(max(abs(y - anchor.y), Self.minimumSide), max(room.height, Self.minimumSide))
        if let ratio {
            width = min(max(width, height * ratio), room.width, room.height * ratio)
            height = width / ratio
        }
        let left = isLeft ? anchor.x - width : anchor.x
        let top = isUp ? anchor.y - height : anchor.y
        return UnitRect(x: min(max(left, 0), 1 - width), y: min(max(top, 0), 1 - height), width: width, height: height)
    }

    /// The largest centred area with this shape.
    public static func centred(ratio: Double) -> UnitRect {
        let (width, height) = (min(1, ratio), min(1, 1 / ratio))
        return UnitRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }
}

extension PDFSplit {
    /// Reads "1-3, 5". Nil when anything in it makes no sense.
    public static func ranges(_ text: String, pageCount: Int) -> PDFSplit? {
        var ranges: [ClosedRange<Int>] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let ends = part.split(whereSeparator: { $0 == "-" || $0 == "–" }).map { Int($0.filter { !$0.isWhitespace }) }
            guard (1...2).contains(ends.count), let first = ends[0], let last = ends[ends.count - 1],
                  first >= 1, first <= last, last <= pageCount else { return nil }
            ranges.append(first...last)
        }
        return .ranges(ranges)
    }
}
