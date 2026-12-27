import AppKit
import Localization
import Observability
import Wheel

/// Draws the ring and handles drops, mouse, keyboard and VoiceOver.
@MainActor
final class WheelView: NSView {
    static let side = 280.0
    private static let outerRadius = 128.0
    private static let innerRadius = 46.0
    private static let maximumWithSymbols = 9

    var text: Translator
    var onDrop: ((_ files: [URL], _ choice: WheelChoice) -> Void)?
    var onChoose: ((WheelChoice) -> Void)?
    var onCancel: (() -> Void)?
    var onDragEnded: (() -> Void)?

    /// Nil until a drag has told us what it carries.
    private var options: [WheelSlice]?
    /// What the current drag carries. Known before the wheel opens, so it never opens empty.
    private var carried: [URL]?
    private var kind = WheelKind.convert
    private var find: ([URL]) -> [WheelSlice] = { _ in [] }
    private var highlighted: Int?
    private var isInteractive = false
    private var elements: [SliceElement] = []
    private var cancelElement: SliceElement?

    init(text: Translator) {
        self.text = text
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        registerForDraggedTypes([.fileURL])
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private var layout: WheelLayout {
        WheelLayout(
            innerRadius: Self.innerRadius, outerRadius: Self.outerRadius, sliceCount: options?.count ?? 0)
    }

    /// Everything is drawn and hit in the coordinates of the usual size.
    func resize(_ scale: Double) {
        setFrameSize(NSSize(width: Self.side * scale, height: Self.side * scale))
        setBoundsSize(NSSize(width: Self.side, height: Self.side))
    }

    /// With `slices` the wheel is used by mouse and keyboard, without them by a drag, which then calls `find`.
    func reset(_ kind: WheelKind, slices: [WheelSlice]?, find: @escaping ([URL]) -> [WheelSlice] = { _ in [] }) {
        self.kind = kind
        self.find = find
        options = slices ?? carried.map(find)
        isInteractive = slices != nil
        highlighted = slices?.isEmpty == false ? 0 : nil
        setAccessibilityLabel(text(kind.title))
        updateElements()
        needsDisplay = true
    }

    /// Files of a drag that opens the wheel. The next `reset` fills it for them.
    func carry(_ files: [URL]) { carried = files.isEmpty ? nil : files }

    /// The drag is over. The next one may carry other files.
    func forgetFiles() { carried = nil }

    /// For a wheel that was moved or filled while the pointer rests.
    func followPointer() { highlight(sliceUnderPointer) }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let options = options ?? []
        if options.isEmpty {
            fillRing(center, from: 0, to: 2 * .pi, color: .windowBackgroundColor)
            if self.options != nil {
                let area = NSRect(x: center.x - 70, y: center.y + Self.innerRadius + 8, width: 140, height: 40)
                drawText(text(kind.emptyText), in: area, size: 13, color: .labelColor)
            }
        }
        for (index, slice) in options.enumerated() {
            let isActive = index == highlighted
            let angles = layout.angles(of: index)
            fillRing(center, from: angles.start, to: angles.end, color: isActive ? .controlAccentColor : .windowBackgroundColor)
            let position = layout.labelCenter(of: index)
            let point = NSPoint(x: center.x + position.x, y: center.y + position.y)
            let color: NSColor = isActive ? .alternateSelectedControlTextColor : .labelColor
            guard options.count <= Self.maximumWithSymbols else {
                // A mixed folder can offer every format. Then only the names fit, further out where slices are wider.
                let outer = NSRect(x: center.x + position.x * 1.18 - 30, y: center.y + position.y * 1.18 - 8, width: 60, height: 16)
                drawText(slice.title, in: outer, size: 11, color: color)
                continue
            }
            drawSymbol(slice.symbol, at: NSPoint(x: point.x, y: point.y + 11), size: 20, color: color)
            // Action names are longer than format names.
            let isLong = kind != .convert
            drawText(slice.title, in: NSRect(x: point.x - 48, y: point.y - 24, width: 96, height: 20),
                     size: isLong ? 12 : 14, color: color)
        }
        let isCancelling = highlighted == nil && self.options != nil
        let circle = NSBezierPath(ovalIn: NSRect(
            x: center.x - Self.innerRadius + 5, y: center.y - Self.innerRadius + 5,
            width: 2 * Self.innerRadius - 10, height: 2 * Self.innerRadius - 10))
        NSColor.windowBackgroundColor.setFill()
        circle.fill()
        (isCancelling ? NSColor.controlAccentColor : .separatorColor).setStroke()
        circle.lineWidth = isCancelling ? 3 : 1
        circle.stroke()
        drawSymbol("xmark", at: NSPoint(x: center.x, y: center.y + 9), size: 13, color: .secondaryLabelColor)
        drawText(text(.wheelCancel), in: NSRect(x: center.x - 38, y: center.y - 20, width: 76, height: 18),
                 size: 12, color: .labelColor)
    }

    private func fillRing(_ center: NSPoint, from start: Double, to end: Double, color: NSColor) {
        // Layout angles run clockwise from the top, AppKit's counterclockwise from the right.
        let isFull = end - start > 2 * .pi - 0.001
        let gap = isFull ? 0 : 0.02
        let first = 90 - (start + gap) * 180 / .pi
        let last = 90 - (end - gap) * 180 / .pi
        let path = NSBezierPath()
        path.appendArc(withCenter: center, radius: Self.outerRadius, startAngle: first, endAngle: last, clockwise: true)
        if isFull { path.close() }
        if isFull { path.move(to: NSPoint(x: center.x, y: center.y + Self.innerRadius)) }
        path.appendArc(withCenter: center, radius: Self.innerRadius, startAngle: last, endAngle: first, clockwise: false)
        path.close()
        path.windingRule = .evenOdd
        color.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private func drawText(_ string: String, in area: NSRect, size: Double, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        NSString(string: string).draw(in: area, withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: color, .paragraphStyle: style])
    }

    private func drawSymbol(_ name: String, at point: NSPoint, size: Double, color: NSColor) {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        image.draw(at: NSPoint(x: point.x - image.size.width / 2, y: point.y - image.size.height / 2),
                   from: .zero, operation: .sourceOver, fraction: 1)
    }

    // MARK: Selection

    private func highlight(_ slice: Int?) {
        guard slice != highlighted else { return }
        highlighted = slice
        needsDisplay = true
        announceFocus()
    }

    /// VoiceOver reads the element this notification names, but only if it is also reported as focused.
    func announceFocus() {
        guard let element = focusedElement else { return }
        NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
    }

    private func slice(at windowPoint: NSPoint) -> Int? {
        let point = convert(windowPoint, from: nil)
        guard case .slice(let index) = layout.hit(x: point.x - bounds.midX, y: point.y - bounds.midY) else { return nil }
        return index
    }

    /// The location in the drag's own report is old when the wheel moved after it.
    private var sliceUnderPointer: Int? {
        guard let window else { return nil }
        return slice(at: window.convertPoint(fromScreen: NSEvent.mouseLocation))
    }

    private func choose(_ slice: Int?) {
        guard let slice, let options, options.indices.contains(slice) else {
            onCancel?()
            return
        }
        onChoose?(options[slice].choice)
    }

    // MARK: Mouse and keyboard

    override var acceptsFirstResponder: Bool { true }

    override func mouseMoved(with event: NSEvent) {
        if isInteractive { highlight(slice(at: event.locationInWindow)) }
    }

    override func mouseUp(with event: NSEvent) {
        if isInteractive { choose(slice(at: event.locationInWindow)) }
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .rightArrow, .downArrow, .tab: moveHighlight(by: 1)
        case .leftArrow, .upArrow, .backTab: moveHighlight(by: -1)
        case .carriageReturn, .enter: choose(highlighted)
        default: super.keyDown(with: event)
        }
    }

    func moveHighlight(by step: Int) { highlight(layout.moving(from: highlighted, by: step)) }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    // MARK: Drag and drop

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private func operation(_ info: any NSDraggingInfo) -> NSDragOperation {
        highlight(sliceUnderPointer)
        guard highlighted != nil else { return [] }
        // Command and Control narrow what the source allows. Never answer .move:
        // the source could then remove the original.
        let allowed = info.draggingSourceOperationMask
        return [.copy, .generic, .link].first { allowed.contains($0) } ?? []
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let files = Self.files(on: sender.draggingPasteboard)
        // Usually the wheel is already filled for them. Searching a folder twice would only take time.
        if files != carried || options?.isEmpty != false { receive(files) }
        return operation(sender)
    }

    /// Fills the wheel for the files of a drag.
    func receive(_ files: [URL]) {
        carried = files
        options = find(files)
        highlighted = nil
        updateElements()
        needsDisplay = true
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { operation(sender) }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { highlight(nil) }

    /// Also sent when Escape cancels the drag while the button is still down.
    override func draggingEnded(_ sender: any NSDraggingInfo) { onDragEnded?() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = Self.files(on: sender.draggingPasteboard)
        // The slice the user saw highlighted, never one that appeared under a resting pointer.
        guard let index = highlighted, let options, options.indices.contains(index),
              !files.isEmpty else { return false }
        onDrop?(files, options[index].choice)
        return true
    }

    // MARK: Accessibility

    /// During a drag the keyboard stays with the other app, so nothing here has the focus.
    private var focusedElement: SliceElement? {
        guard isInteractive else { return nil }
        guard let highlighted, elements.indices.contains(highlighted) else { return cancelElement }
        return elements[highlighted]
    }

    // AppKit asks on the main thread but does not declare it.
    override nonisolated var accessibilityFocusedUIElement: Any? {
        MainActor.assumeIsolated { MainThreadValue(value: focusedElement) }.value ?? super.accessibilityFocusedUIElement
    }

    private func updateElements() {
        elements = (options ?? []).enumerated().map { index, slice in
            let position = layout.labelCenter(of: index)
            let frame = NSRect(x: bounds.midX + position.x - 35, y: bounds.midY + position.y - 30, width: 70, height: 60)
            return SliceElement(
                label: "\(text(kind.title)) \(slice.title)", frame: frame, parent: self,
                isFocused: { [weak self] in self?.isInteractive == true && self?.highlighted == index },
                focus: { [weak self] in self?.highlight(index) }, action: { [weak self] in self?.choose(index) })
        }
        let center = NSRect(x: bounds.midX - 40, y: bounds.midY - 40, width: 80, height: 80)
        let cancel = SliceElement(
            label: text(.wheelCancel), frame: center, parent: self,
            isFocused: { [weak self] in self?.isInteractive == true && self?.highlighted == nil },
            focus: { [weak self] in self?.highlight(nil) }, action: { [weak self] in self?.onCancel?() })
        cancelElement = cancel
        setAccessibilityChildren(elements + [cancel])
    }
}

/// Carries a value out of `assumeIsolated`. It is created and read on the main thread only.
private struct MainThreadValue: @unchecked Sendable { let value: Any? }

@MainActor
private final class SliceElement: NSAccessibilityElement {
    private nonisolated let isFocused: @MainActor @Sendable () -> Bool
    private nonisolated let focus: @MainActor @Sendable () -> Void
    private nonisolated let action: @MainActor @Sendable () -> Void

    init(
        label: String, frame: NSRect, parent: NSView, isFocused: @escaping @MainActor @Sendable () -> Bool,
        focus: @escaping @MainActor @Sendable () -> Void, action: @escaping @MainActor @Sendable () -> Void
    ) {
        self.isFocused = isFocused
        self.focus = focus
        self.action = action
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityParent(parent)
        setAccessibilityFrameInParentSpace(frame)
    }

    // AppKit calls these on the main thread but does not declare it.
    override nonisolated func isAccessibilityFocused() -> Bool {
        let isFocused = isFocused
        return MainActor.assumeIsolated { isFocused() }
    }

    override nonisolated func setAccessibilityFocused(_ isFocused: Bool) {
        let focus = focus
        if isFocused { MainActor.assumeIsolated { focus() } }
    }

    override nonisolated func accessibilityPerformPress() -> Bool {
        let action = action
        MainActor.assumeIsolated { action() }
        return true
    }
}
