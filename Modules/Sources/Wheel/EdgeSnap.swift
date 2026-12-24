import CoreGraphics

/// Aligns a floating window with the screen edge it was dropped near.
public enum EdgeSnap {
    public static func origin(of frame: CGRect, in area: CGRect, distance: Double) -> CGPoint {
        CGPoint(
            x: snapped(frame.minX, length: frame.width, from: area.minX, to: area.maxX, distance),
            y: snapped(frame.minY, length: frame.height, from: area.minY, to: area.maxY, distance))
    }

    private static func snapped(_ start: Double, length: Double, from low: Double, to high: Double, _ distance: Double) -> Double {
        if start < low + distance { return low }
        if start + length > high - distance { return max(low, high - length) }
        return start
    }
}
