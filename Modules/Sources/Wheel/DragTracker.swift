import Observability

/// Decides from plain input states when a drag should open the wheel.
/// It sees the drag pasteboard's change counter, never its content.
public struct DragTracker: Sendable {
    public enum Action: Sendable, Equatable { case open(WheelKind), end }

    private var idleCount: Int
    private var isDragging = false
    private var isIgnored = false
    private var lastKey: WheelKind?

    public init(changeCount: Int) { idleCount = changeCount }

    public mutating func mouseDown(changeCount: Int) {
        idleCount = changeCount
        isDragging = false
        isIgnored = false
        lastKey = nil
    }

    /// A drag out of this app opens no wheel, whatever key is pressed, until the button is released.
    public mutating func ignoreDrag() {
        isDragging = false
        isIgnored = true
        lastKey = nil
    }

    /// The drag is over although the button may still be down, for example after Escape.
    public mutating func dragEnded(changeCount: Int) {
        idleCount = changeCount
        isDragging = false
    }

    /// A drag begins when the counter moves while the button is down. Pressing a key again reopens its wheel.
    public mutating func update(changeCount: Int, isButtonDown: Bool, key: WheelKind?) -> Action? {
        guard isButtonDown else {
            idleCount = changeCount
            isIgnored = false
            lastKey = nil
            defer { isDragging = false }
            return isDragging ? .end : nil
        }
        guard !isIgnored, isDragging || changeCount != idleCount else { return nil }
        isDragging = true
        defer { lastKey = key }
        guard let key, key != lastKey else { return nil }
        return .open(key)
    }
}
