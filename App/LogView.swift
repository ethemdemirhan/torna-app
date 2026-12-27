import AppKit
import Localization
import Observability
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class LogModel {
    var search = ""
    private(set) var entries: [LogEntry] = []
    var order = LogEntry.newestFirst { didSet { entries = entries.ordered(by: order) } }
    /// Counts how often the window was opened, so the list can move back to its top.
    private(set) var openings = 0
    private(set) var failure: ErrorCode?
    var export: String?
    @ObservationIgnored private let reader: LogReader

    init(reader: LogReader) { self.reader = reader }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    var isInvalid: Bool { !query.isEmpty && TraceID(query) == nil }

    /// Every opening starts with the newest event, whatever order was chosen before.
    func open() async {
        order = LogEntry.newestFirst
        await load()
        openings += 1
    }

    func load() async {
        guard !isInvalid else {
            entries = []
            return
        }
        do {
            let records = try await reader.records(trace: TraceID(query))
            try Task.checkCancellation()
            entries = records.enumerated().map { LogEntry(id: $0.offset, record: $0.element) }.ordered(by: order)
            failure = nil
        } catch is CancellationError {
            return // a newer search has replaced this one
        } catch {
            entries = []
            failure = (error as? CodedError)?.code ?? .internalError
        }
    }

    func prepareExport() {
        // A diagnostics file is read from old to new, whatever the screen shows.
        do { export = try LogReader.diagnostics(entries.sorted { $0.id < $1.id }.map(\.record)) } catch { failure = .internalError }
    }

    /// Never replaces a file, even when the save panel would allow it.
    func save(_ text: String, to url: URL) {
        do {
            try Data(text.utf8).write(to: url, options: .withoutOverwriting)
            export = nil
            failure = nil
        } catch {
            export = nil
            failure = FileManager.default.fileExists(atPath: url.path) ? .outputNameUnavailable : .outputWriteFailed
        }
    }
}

struct LogView: View {
    let language: LanguageModel
    @Bindable var model: LogModel

    var body: some View {
        let text = language.text
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(text(.logSearch), text: $model.search).textFieldStyle(.roundedBorder).font(.body.monospaced())
                Button(text(.logRefresh)) { Task { await model.load() } }
                Button(text(.logExport)) { model.prepareExport() }.disabled(model.entries.isEmpty)
            }
            if let failure = model.failure {
                Label(text.explanation(failure), systemImage: "exclamationmark.triangle.fill")
            }
            if model.entries.isEmpty {
                ContentUnavailableView(
                    text(model.isInvalid ? .logInvalid : .logEmpty), systemImage: "text.magnifyingglass")
                    // Fills the window, so the search field stays at the top.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { table($0) }
            }
        }
        .padding(14)
        .frame(minWidth: 760, minHeight: 380)
        .task(id: model.search) { await model.load() }
        .sheet(isPresented: Binding(get: { model.export != nil }, set: { if !$0 { model.export = nil } })) {
            exportSheet(model.export ?? "")
        }
        .environment(\.locale, language.selection.locale)
    }

    private func table(_ scroll: ScrollViewProxy) -> some View {
        let text = language.text
        return Table(model.entries, sortOrder: $model.order) {
            TableColumn(Text(verbatim: text(.logTime)), value: \.time) { entry in
                cell(entry.time.formatted(.dateTime.day().month().hour().minute().second()
                    .secondFraction(.fractional(3)).locale(language.selection.locale)))
            }
            .width(min: 130)
            TableColumn(Text(verbatim: text(.logLevel)), value: \.level) { cell($0.level.rawValue) }.width(60)
            TableColumn(Text(verbatim: text(.logJob)), value: \.job, comparator: EmptyLast<Int>()) { entry in
                cell(entry.record.trace?.jobId?.description)
            }
            .width(55)
            TableColumn(Text(verbatim: text(.logEvent)), value: \.event) { cell($0.event).help($0.record.message) }
                .width(min: 140)
            TableColumn(Text(verbatim: text(.logResult)), value: \.result, comparator: EmptyLast<String>()) { cell($0.result) }
                .width(min: 120)
            TableColumn(Text(verbatim: text(.logDuration)), value: \.duration, comparator: EmptyLast<Int64>()) { entry in
                cell(entry.duration.map { "\($0) ms" })
            }
            .width(75)
            TableColumn(Text(verbatim: text(.failureTrace)), value: \.trace, comparator: EmptyLast<String>()) { cell($0.trace) }
        }
        .onChange(of: model.openings) {
            // .top would also centre the columns sideways.
            if let first = model.entries.first { scroll.scrollTo(first.id, anchor: .topLeading) }
        }
    }

    private func cell(_ value: String?) -> Text { Text(verbatim: value ?? "–").font(.callout.monospaced()) }

    private func exportSheet(_ content: String) -> some View {
        let text = language.text
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: text(.exportTitle)).font(.headline)
            Text(verbatim: text(.exportDetail)).foregroundStyle(.secondary)
            TextEditor(text: .constant(content)).font(.caption.monospaced())
            HStack {
                Spacer()
                Button(text(.exportCancel)) { model.export = nil }.keyboardShortcut(.cancelAction)
                Button(text(.exportSave)) { save(content) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 720, height: 440)
    }

    private func save(_ content: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let stamp = Date().formatted(.iso8601.timeSeparator(.omitted).dateSeparator(.omitted))
        panel.nameFieldStringValue = "diagnostics-\(stamp).txt"
        if panel.runModal() == .OK, let url = panel.url { model.save(content, to: url) }
    }
}
