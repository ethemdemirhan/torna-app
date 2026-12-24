import AppKit
import Core
import Localization
import Observability
import Observation
import SwiftUI
import UniformTypeIdentifiers
import Wheel

/// Files put aside until the app quits.
@MainActor
@Observable
final class ShelfModel {
    private(set) var shelf = Shelf()
    private(set) var isFull = false
    var selection: Set<UUID> = []
    var previewed: Shelf.Item?
    @ObservationIgnored var onAdd: (() -> Void)?

    var selectedFiles: [URL] { shelf.items.filter { selection.contains($0.id) }.map(\.url) }

    func add(_ files: [URL]) {
        isFull = !shelf.add(files)
        onAdd?()
    }

    func removeSelected() {
        shelf.remove(selection)
        selection = []
        isFull = false
    }

    func clear() {
        shelf = Shelf()
        selection = []
        isFull = false
    }

    /// Called while the folder of the result is still open to the app. Afterwards only a reference keeps the file readable.
    func addResult(_ result: URL, of original: URL) {
        guard shelf.contains(original), case .present(let file) = FileReference(result).locate() else { return }
        if !shelf.addResult(file, of: original) { isFull = true }
    }

    func replace(_ old: URL, with new: URL) { shelf.replace(old, with: new) }

    func preview() { previewed = shelf.items.first { selection.contains($0.id) } }
}

/// Floats over other apps without taking the keyboard from them, and lines up with a nearby screen edge.
@MainActor
final class ShelfWindow: NSObject, NSWindowDelegate {
    private static let snapDistance = 28.0
    private let panel: NSPanel
    private var settling: Task<Void, Never>?

    init(_ content: some View) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 320),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.contentViewController = NSHostingController(rootView: content)
        panel.setContentSize(NSSize(width: 260, height: 320))
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        if let area = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width, y: area.midY - panel.frame.height / 2))
        }
        panel.setFrameAutosaveName("Shelf")
    }

    var title: String {
        get { panel.title }
        set { panel.title = newValue }
    }

    func show() {
        snap()
        panel.orderFrontRegardless()
    }

    func windowDidMove(_ notification: Notification) {
        settling?.cancel()
        settling = Task { [weak self] in
            // Waits until the user lets go. Moving the window during the drag would fight the pointer.
            repeat {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            } while NSEvent.pressedMouseButtons & 1 == 1
            self?.snap()
        }
    }

    private func snap() {
        guard let area = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let origin = EdgeSnap.origin(of: panel.frame, in: area, distance: Self.snapDistance)
        if origin != panel.frame.origin { panel.setFrameOrigin(origin) }
    }
}

struct ShelfView: View {
    let language: LanguageModel
    @Bindable var model: ShelfModel
    let preview: PreviewFile
    let run: (FileAction, [URL]) -> Void
    let openWheel: (WheelKind, [URL]) -> Void
    /// True when files are dragged out of the shelf, false when that drag is over.
    let dragging: (Bool) -> Void

    var body: some View {
        let text = language.text
        VStack(spacing: 0) {
            ShelfTable(
                items: model.shelf.items, selection: $model.selection, menu: menu(text),
                add: { model.add($0) }, remove: { model.removeSelected() }, preview: { model.preview() },
                copy: { run(.copy, model.selectedFiles) }, dragging: dragging)
                .overlay {
                    if model.shelf.items.isEmpty {
                        Text(verbatim: text(.shelfEmpty)).font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(20).allowsHitTesting(false)
                    }
                }
                .popover(item: $model.previewed) { PreviewView(file: $0.url, loader: preview, text: text) }
            if model.isFull { Text(verbatim: text(.shelfFull)).font(.callout).padding(6) }
            Divider()
            HStack {
                button(.filePreview, "eye", text) { model.preview() }.disabled(model.selection.count != 1)
                button(.jobShowInFinder, "magnifyingglass", text) { show() }.disabled(model.selection.isEmpty)
                button(.actionCopy, "doc.on.doc", text) { run(.copy, model.selectedFiles) }.disabled(model.selection.isEmpty)
                button(.actionCopyPath, "text.quote", text) { run(.copyPath, model.selectedFiles) }.disabled(model.selection.isEmpty)
                button(.shelfRemove, "minus.circle", text) { model.removeSelected() }.disabled(model.selection.isEmpty)
                Spacer()
                button(.shelfClear, "xmark.bin", text) { model.clear() }.disabled(model.shelf.items.isEmpty)
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
        .frame(minWidth: 230, minHeight: 180)
        .environment(\.locale, language.selection.locale)
    }

    private func show() { NSWorkspace.shared.activateFileViewerSelecting(model.selectedFiles) }

    private func menu(_ text: Translator) -> [(title: String, action: () -> Void)] {
        [
            (text(.shelfConvert), { openWheel(.convert, model.selectedFiles) }),
            (text(.shelfTools), { openWheel(.tools, model.selectedFiles) }),
            (text(.filePreview), { model.preview() }), (text(.jobShowInFinder), { show() }),
            (text(.actionCopy), { run(.copy, model.selectedFiles) }),
            (text(.actionCopyPath), { run(.copyPath, model.selectedFiles) }),
            (text(.shelfRemove), { model.removeSelected() }),
        ]
    }

    private func button(_ key: TextKey, _ symbol: String, _ text: Translator, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }.help(text(key)).accessibilityLabel(text(key))
    }
}

/// AppKit table, because SwiftUI lists cannot drag several selected files to other apps as real files.
private struct ShelfTable: NSViewRepresentable {
    let items: [Shelf.Item]
    @Binding var selection: Set<UUID>
    let menu: [(title: String, action: () -> Void)]
    let add: ([URL]) -> Void
    let remove: () -> Void
    let preview: () -> Void
    let copy: () -> Void
    let dragging: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyTable()
        let column = NSTableColumn(identifier: .init("file"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 28
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.registerForDraggedTypes([.fileURL])
        // Moving the files away is not offered. With .link, Finder would make aliases instead of copies.
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        // The wheel and the main window take files from here as they do from Finder.
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.onKey = { [coordinator = context.coordinator] in coordinator.handle($0) }
        context.coordinator.table = table
        table.menu = NSMenu()
        table.menu?.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let isChanged = coordinator.parent.items != items
        coordinator.parent = self
        guard let table = scroll.documentView as? NSTableView else { return }
        coordinator.isUpdating = true
        if isChanged { table.reloadData() }
        let rows = IndexSet(items.indices.filter { selection.contains(items[$0].id) })
        if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
        coordinator.isUpdating = false
    }

    final class KeyTable: NSTableView {
        enum Key { case remove, preview, copy }
        var onKey: ((Key) -> Void)?

        /// The keys choose the wheel. Otherwise Command and Control would forbid the copy, and nothing could be dropped.
        override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

        override func keyDown(with event: NSEvent) {
            switch event.charactersIgnoringModifiers {
            case "\u{7F}", "\u{F728}": onKey?(.remove)
            case " ": onKey?(.preview)
            default: super.keyDown(with: event)
            }
        }

        @objc func copy(_ sender: Any?) { onKey?(.copy) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: ShelfTable
        var isUpdating = false
        weak var table: NSTableView?

        init(_ parent: ShelfTable) { self.parent = parent }

        func handle(_ key: KeyTable.Key) {
            guard !parent.selection.isEmpty else { return }
            switch key {
            case .remove: parent.remove()
            case .preview: parent.preview()
            case .copy: parent.copy()
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.items.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard parent.items.indices.contains(row) else { return nil }
            let file = parent.items[row].url
            let cell = NSTableCellView()
            // The icon of the type, not of the file, so nothing is read from the file.
            let type = file.hasDirectoryPath ? UTType.folder : UTType(filenameExtension: file.pathExtension) ?? .data
            let icon = NSImageView(image: NSWorkspace.shared.icon(for: type))
            let label = NSTextField(labelWithString: file.lastPathComponent)
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let stack = NSStackView(views: [icon, label])
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            cell.textField = label
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20),
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            cell.toolTip = file.path(percentEncoded: false)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table = notification.object as? NSTableView else { return }
            parent.selection = Set(table.selectedRowIndexes.filter(parent.items.indices.contains).map { parent.items[$0].id })
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            parent.items.indices.contains(row) ? parent.items[row].url as NSURL : nil
        }

        func tableView(
            _ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
            forRowIndexes rowIndexes: IndexSet
        ) { parent.dragging(true) }

        func tableView(
            _ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) { parent.dragging(false) }

        func tableView(
            _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
            proposedDropOperation operation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard info.draggingSource as? NSTableView !== tableView else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            // Never .move, because the source could then remove the original.
            return [.link, .copy, .generic].first { info.draggingSourceOperationMask.contains($0) } ?? []
        }

        func tableView(
            _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
            dropOperation operation: NSTableView.DropOperation
        ) -> Bool {
            let files = info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !files.isEmpty else { return false }
            parent.add(files)
            return true
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            // A right click outside the selection acts on the clicked row, as in Finder.
            guard let table = table, table.clickedRow >= 0 else { return }
            if !table.selectedRowIndexes.contains(table.clickedRow) {
                table.selectRowIndexes([table.clickedRow], byExtendingSelection: false)
            }
            for (index, entry) in parent.menu.enumerated() {
                let item = NSMenuItem(title: entry.title, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                menu.addItem(item)
            }
        }

        @objc private func choose(_ item: NSMenuItem) {
            guard parent.menu.indices.contains(item.tag) else { return }
            parent.menu[item.tag].action()
        }
    }
}
