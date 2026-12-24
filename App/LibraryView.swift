import AppKit
import Core
import FileSecurity
import Localization
import Observability
import Observation
import SwiftUI

/// History for the interface. Looks a file up only when its row is shown.
@MainActor
@Observable
final class LibraryModel {
    struct Key: Hashable {
        let record: UUID
        let index: Int
    }

    private(set) var records: [LibraryRecord]
    private(set) var places: [Key: FileReference.Location] = [:]
    var search = ""
    /// Grows when a window comes forward, because files may have moved in the meantime.
    private(set) var visit = 0
    var isEnabled: Bool { didSet { store.isEnabled = isEnabled } }
    @ObservationIgnored private let store: LibraryStore

    init(store: LibraryStore) {
        self.store = store
        records = store.records
        isEnabled = store.isEnabled
    }

    func refresh() { visit += 1 }

    func shown(_ locale: Locale) -> [LibraryRecord] {
        let words = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.filter { $0.matches(words, locale: locale) }
    }

    func add(_ record: LibraryRecord) {
        store.add(record)
        records = store.records
    }

    func remove(_ id: UUID) {
        store.remove(id)
        records = store.records
        places = places.filter { $0.key.record != id }
    }

    func removeAll() {
        store.removeAll()
        records = store.records
        places = [:]
    }

    /// Keeps a known file while it is still in place, because every new lookup holds a permission until the app quits.
    func locate(_ key: Key, _ file: FileReference) async {
        switch places[key] {
        case .present(let url)?, .moved(let url)?:
            if FileManager.default.fileExists(atPath: url.path) { return }
        case .missing?, nil: break
        }
        places[key] = await Self.find(file)
    }

    /// Away from the main thread, because a sleeping disk can take seconds to answer.
    @concurrent private static func find(_ file: FileReference) async -> FileReference.Location { file.locate() }
}

struct LibraryView: View {
    let language: LanguageModel
    @Bindable var model: LibraryModel
    let preview: PreviewFile
    let run: (FileAction, [URL]) -> Void
    let reuse: (URL) -> Void
    @State private var isAsking = false

    var body: some View {
        let text = language.text
        let records = model.shown(language.selection.locale)
        VStack(spacing: 0) {
            TextField(text(.librarySearch), text: $model.search).textFieldStyle(.roundedBorder).padding(12)
            if !model.isEnabled {
                Label(text(.libraryOff), systemImage: "info.circle").font(.callout).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            if records.isEmpty {
                ContentUnavailableView(
                    text(model.records.isEmpty ? .libraryEmpty : .libraryNoMatch), systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(records) { record in
                    Section {
                        // The key includes the record. Equal row IDs in two sections would show the wrong file.
                        ForEach(record.items.indices.map { LibraryModel.Key(record: record.id, index: $0) }, id: \.self) { key in
                            LibraryRow(
                                key: key, item: record.items[key.index], model: model, text: text,
                                preview: preview, run: run, reuse: reuse)
                        }
                    } header: { header(record, text) }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button(text(.libraryClear)) { isAsking = true }.disabled(model.records.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 360)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in model.refresh() }
        .alert(Text(verbatim: text(.libraryClearQuestion)), isPresented: $isAsking) {
            Button(text(.libraryClear), role: .destructive) { model.removeAll() }
            Button(text(.exportCancel), role: .cancel) {}
        } message: { Text(verbatim: text(.libraryClearDetail)) }
        .environment(\.locale, language.selection.locale)
    }

    private func header(_ record: LibraryRecord, _ text: Translator) -> some View {
        HStack {
            Text(verbatim: title(record.kind, text)).bold()
            if record.fileCount > 1 { Text(verbatim: text(.libraryFiles, String(record.fileCount))) }
            Spacer()
            Text(verbatim: record.date.formatted(
                .dateTime.day().month().year().hour().minute().locale(language.selection.locale)))
            Button { model.remove(record.id) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).help(text(.libraryRemove)).accessibilityLabel(text(.libraryRemove))
        }
        .font(.callout)
    }

    private func title(_ kind: LibraryRecord.Kind, _ text: Translator) -> String {
        switch kind {
        case .conversion(let format): text(.libraryConverted, format.title)
        case .action(let action): text(action.title)
        case .tool(let tool): text(tool.title)
        }
    }
}

private struct LibraryRow: View {
    let key: LibraryModel.Key
    let item: LibraryRecord.Item
    let model: LibraryModel
    let text: Translator
    let preview: PreviewFile
    let run: (FileAction, [URL]) -> Void
    let reuse: (URL) -> Void
    @State private var isPreviewed = false

    var body: some View {
        let place = model.places[key]
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.shown?.name ?? text(.libraryPasted)).lineLimit(1).truncationMode(.middle)
                    .help(item.shown?.path ?? "")
                if let note = note(place) { Text(verbatim: note).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer()
            if let file = url(place) {
                button(.filePreview, "eye") { isPreviewed = true }
                    .popover(isPresented: $isPreviewed) { PreviewView(file: file, loader: preview, text: text) }
                button(.jobShowInFinder, "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                button(.actionCopy, "doc.on.doc") { run(.copy, [file]) }
                button(.actionShelf, "tray.full") { run(.shelf, [file]) }
                button(.libraryReuse, "arrow.triangle.2.circlepath") { reuse(file) }
            }
        }
        .buttonStyle(.borderless)
        .task(id: model.visit) { if let file = item.shown { await model.locate(key, file) } }
    }

    private func url(_ place: FileReference.Location?) -> URL? {
        switch place {
        case .present(let url)?, .moved(let url)?: url
        case .missing?, nil: nil
        }
    }

    private func note(_ place: FileReference.Location?) -> String? {
        if !item.isCompleted { return text(.libraryFailed) }
        switch place {
        case .moved(let url)?: return "\(text(.fileMoved)): \(url.lastPathComponent)"
        case .missing?: return text(.fileMissing)
        case .present?, nil: return nil
        }
    }

    private func button(_ key: TextKey, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }.help(text(key)).accessibilityLabel(text(key))
    }
}
