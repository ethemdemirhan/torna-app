import AppKit
import Observability
import Wheel

private final class WheelPanel: NSPanel {
    var takesKeyboard = false
    var onResignKey: (() -> Void)?
    override var canBecomeKey: Bool { takesKeyboard }

    override func resignKey() {
        super.resignKey()
        if takesKeyboard { onResignKey?() }
    }
}

/// Opens the wheel, either during a drag or for files chosen inside this app.
@MainActor
final class WheelController {
    private let panel: WheelPanel
    private let view: WheelView
    private let language: LanguageModel
    private let log: EventLog
    private let model: WheelModel
    private let start: (_ files: [URL], _ choice: WheelChoice, _ trace: TraceContext) -> Void
    private var tracker = DragTracker(changeCount: NSPasteboard(name: .drag).changeCount)
    private var monitors: [Any] = []
    private var timer: Timer?
    private var onDismiss: (() -> Void)?
    private var session: (trace: TraceContext, opened: ContinuousClock.Instant)?

    init(
        language: LanguageModel, model: WheelModel, log: EventLog,
        start: @escaping (_ files: [URL], _ choice: WheelChoice, _ trace: TraceContext) -> Void
    ) {
        self.language = language
        self.model = model
        self.log = log
        self.start = start
        view = WheelView(text: language.text)
        panel = WheelPanel(
            contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = view
        view.onDrop = { [weak self] files, choice in self?.finish(files, choice) }
        panel.onResignKey = { [weak self] in self?.dismiss() }
        view.onCancel = { [weak self] in self?.dismiss() }
        view.onDragEnded = { [weak self] in self?.dragEnded() }
    }

    /// Mouse events only. Watching keys would need the Accessibility permission.
    func watchDrags() {
        let handlers: [(NSEvent.EventTypeMask, @MainActor () -> Void)] = [
            (.leftMouseDown, { [weak self] in self?.mouseDown() }),
            (.leftMouseDragged, { [weak self] in self?.poll() }),
            (.leftMouseUp, { [weak self] in self?.poll() }),
        ]
        monitors = handlers.compactMap { mask, handler in
            NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in MainActor.assumeIsolated { handler() } }
        }
    }

    /// Files dragged off the shelf are on their way to another place, so the keys open no wheel for them.
    func ownDragBegan() { tracker.ignoreDrag() }

    /// Keyboard and VoiceOver path.
    func open(
        _ kind: WheelKind, slices: [WheelSlice], over window: NSWindow?,
        choose: @escaping (WheelChoice, TraceContext) -> Void,
        dismissed: @escaping () -> Void = {}
    ) {
        if session != nil { dismiss() }
        let frame = window?.frame ?? NSScreen.main?.visibleFrame ?? .zero
        show(kind, at: NSPoint(x: frame.midX, y: frame.midY), slices: slices)
        onDismiss = dismissed
        view.onChoose = { [weak self] choice in
            guard let self, let session = self.session else { return }
            self.close()
            choose(choice, session.trace)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
        view.announceFocus()
    }

    private func mouseDown() {
        tracker.mouseDown(changeCount: NSPasteboard(name: .drag).changeCount)
        view.forgetFiles()
        if panel.takesKeyboard { dismiss() }
    }

    /// After a drop the session is already closed, so only a cancelled or missed drop dismisses the wheel here.
    private func dragEnded() {
        tracker.dragEnded(changeCount: NSPasteboard(name: .drag).changeCount)
        view.forgetFiles()
        dismiss()
    }

    private func poll() {
        let pasteboard = NSPasteboard(name: .drag)
        let action = tracker.update(
            changeCount: pasteboard.changeCount, isButtonDown: NSEvent.pressedMouseButtons & 1 == 1,
            key: model.pressedKind)
        switch action {
        case .open(let kind):
            // Nothing is read before the key asks for the wheel.
            guard pasteboard.availableType(from: [.fileURL]) != nil else { return }
            // macOS reports a drag to the wheel only when the pointer moves. Waiting for that would leave the wheel empty.
            view.carry(WheelView.files(on: pasteboard))
            show(kind, at: NSEvent.mouseLocation, slices: nil)
        case .end:
            view.forgetFiles()
            timer?.invalidate()
            timer = nil
            // The drop arrives shortly after the button is released.
            Task { [weak self, trace = session?.trace] in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                if let self, let trace, self.session?.trace == trace { self.dismiss() }
            }
        case nil:
            // Notices a key pressed while the pointer rests.
            watchButton()
        }
    }

    /// Looks at the keys until the button is released.
    private func watchButton() {
        guard timer == nil, NSEvent.pressedMouseButtons & 1 == 1 else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.poll()
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self.timer?.invalidate()
                    self.timer = nil
                }
            }
        }
        // The default mode stands still while this app itself drags something.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func show(_ kind: WheelKind, at point: NSPoint, slices: [WheelSlice]?) {
        // Another key during the same drag changes the wheel in place, so it neither flickers nor waits for the pointer.
        if session != nil { dismiss(hiding: panel.takesKeyboard || slices != nil) }
        let trace = TraceContext.root()
        session = (trace, .now)
        let side = WheelView.side * model.size.scale
        panel.setContentSize(NSSize(width: side, height: side))
        view.resize(model.size.scale)
        view.text = language.text
        view.reset(kind, slices: slices) { [model, text = language.text] files in
            // A huge folder may not block the drag, so the search stops early here. The drop searches again in full.
            model.slices(kind, for: files, within: .milliseconds(300), text)
        }
        panel.takesKeyboard = slices != nil
        // Never drawn on a borderless panel. VoiceOver reads it when the wheel opens.
        panel.title = language.text(kind.title)
        var origin = NSPoint(x: point.x - side / 2, y: point.y - side / 2)
        if let area = (NSScreen.screens.first { $0.frame.contains(point) })?.frame {
            origin.x = min(max(origin.x, area.minX), area.maxX - side)
            origin.y = min(max(origin.y, area.minY), area.maxY - side)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        if slices == nil { view.followPointer() }
        log.emit(.wheelOpened, .wheel, trace: trace, fields: LogFields(wheel: kind))
    }

    private func finish(_ files: [URL], _ choice: WheelChoice) {
        guard let session else { return }
        close()
        start(files, choice, session.trace)
    }

    private func dismiss(hiding: Bool = true) {
        guard let session else { return }
        let dismissed = onDismiss
        close(hiding: hiding)
        dismissed?()
        log.emit(.wheelDismissed, .wheel, trace: session.trace,
                 fields: LogFields(durationMs: milliseconds(since: session.opened)))
    }

    private func close(hiding: Bool = true) {
        session = nil
        if hiding { panel.orderOut(nil) }
        panel.takesKeyboard = false
        view.onChoose = nil
        onDismiss = nil
    }
}
