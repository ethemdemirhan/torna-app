/// A point in fractions of the upright picture, measured from its top left corner.
public struct UnitPoint2D: Sendable, Codable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    var isValid: Bool { (0...1).contains(x) && (0...1).contains(y) }
}

/// An area in fractions of the upright picture, measured from its top left corner.
public struct UnitRect: Sendable, Codable, Equatable {
    /// Room for rounding when an area touches the right or lower edge.
    private static let tolerance = 1e-6
    public static let full = UnitRect(x: 0, y: 0, width: 1, height: 1)
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Between two corners, in any direction.
    public init(from start: UnitPoint2D, to end: UnitPoint2D) {
        self.init(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
    }

    /// Comparisons with NaN are false, so damaged numbers are refused as well.
    var isValid: Bool {
        x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1 + Self.tolerance && y + height <= 1 + Self.tolerance
    }

    /// The smallest whole pixels that cover the area completely, so that a redaction never leaves an edge visible.
    public func pixels(width imageWidth: Int, height imageHeight: Int) -> PixelRect {
        func range(_ start: Double, _ length: Double, _ size: Int) -> (Int, Int) {
            let first = min(max(0, Int((start * Double(size) + Self.tolerance).rounded(.down))), size - 1)
            let last = min(size, max(first + 1, Int(((start + length) * Double(size) - Self.tolerance).rounded(.up))))
            return (first, last - first)
        }
        let (left, width) = range(x, width, imageWidth)
        let (top, height) = range(y, height, imageHeight)
        return PixelRect(x: left, y: top, width: width, height: height)
    }
}

public struct PixelRect: Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// sRGB, each part from 0 to 1.
public struct PlanColor: Sendable, Codable, Equatable {
    public static let black = PlanColor(red: 0, green: 0, blue: 0)
    public static let white = PlanColor(red: 1, green: 1, blue: 1)
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    var isValid: Bool { [red, green, blue].allSatisfy { (0...1).contains($0) } }
}
