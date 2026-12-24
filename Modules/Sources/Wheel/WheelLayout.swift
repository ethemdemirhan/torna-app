import Foundation

/// Ring geometry. Slice 0 is centred at the top and slices follow clockwise.
/// Coordinates are relative to the centre, with y pointing up.
public struct WheelLayout: Sendable, Equatable {
    public enum Hit: Sendable, Equatable {
        case center, outside
        case slice(Int)
    }

    public let innerRadius: Double
    public let outerRadius: Double
    public let sliceCount: Int

    public init(innerRadius: Double, outerRadius: Double, sliceCount: Int) {
        self.innerRadius = innerRadius
        self.outerRadius = outerRadius
        self.sliceCount = max(0, sliceCount)
    }

    private var step: Double { 2 * .pi / Double(max(1, sliceCount)) }

    public func hit(x: Double, y: Double) -> Hit {
        let distance = hypot(x, y)
        if distance < innerRadius { return .center }
        guard distance <= outerRadius, sliceCount > 0 else { return .outside }
        let turn = 2 * Double.pi
        let angle = (atan2(x, y) + turn + step / 2).truncatingRemainder(dividingBy: turn)
        return .slice(min(sliceCount - 1, Int(angle / step)))
    }

    /// Clockwise angles from the top, in radians.
    public func angles(of slice: Int) -> (start: Double, end: Double) {
        let middle = Double(slice) * step
        return (middle - step / 2, middle + step / 2)
    }

    /// Where the label of a slice belongs.
    public func labelCenter(of slice: Int) -> (x: Double, y: Double) {
        let angle = Double(slice) * step
        let radius = (innerRadius + outerRadius) / 2
        return (sin(angle) * radius, cos(angle) * radius)
    }

    /// Next slice for the arrow keys, wrapping around.
    public func moving(from slice: Int?, by offset: Int) -> Int? {
        guard sliceCount > 0 else { return nil }
        guard let slice else { return offset > 0 ? 0 : sliceCount - 1 }
        return ((slice + offset) % sliceCount + sliceCount) % sliceCount
    }
}
