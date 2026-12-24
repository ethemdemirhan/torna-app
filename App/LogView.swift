import AppKit
import Localization
import Observability
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class LogModel {
    var search = ""
    private(set) var entries: [Entry] = []
    private(set) var failure: ErrorCode?
    var export: String?
    @ObservationIgnored private let reader: LogReader

    struct Entry: Identifiable {
        let id: Int
        let record: LogRecord
    }

    init(reader: LogReader) { self.reader = reader }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    var isInvalid: Bool { !query.isEmpty && TraceID(query) == nil }

    func load() async {
        guard !isInvalid else {
            entries = []
            return
        }
        do {
            let records = try await reader.records(trace: TraceID(query))
            try Task.checkCancellation()
            entries = records.enumerated().map { Entry(id: $0.offset, record: $0.element) }
            failure = nil
        } catch is CancellationError {
            return // a newer search has replaced this one
        } catch {
            entries = []
            failure = (error as? CodedError)?.code ?? .internalError
        }
    }

    func prepareExport() {
        do { export = try LogReader.diagnostics(entries.map(\.record)) } catch { failure = .internalError }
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
                Table(model.entries) {
                    TableColumn(Text(verbatim: text(.logTime))) { entry in
                        cell(entry.record.timestamp.formatted(.dateTime.day().month().hour().minute().second()
                            .secondFraction(.fractional(3)).locale(language.selection.locale)))
                    }
                    .width(min: 130)
                    TableColumn(Text(verbatim: text(.logLevel))) { cell($0.record.level.rawValue) }.width(50)
                    TableColumn(Text(verbatim: text(.logJob))) { cell($0.record.trace?.jobId?.description) }.width(55)
                    TableColumn(Text(verbatim: text(.logEvent))) { entry in
                        cell(entry.record.fields.step?.rawValue ?? entry.record.event.rawValue)
                            .help(entry.record.message)
                    }
                    .width(min: 140)
                    TableColumn(Text(verbatim: text(.logResult))) { entry in
                        cell(entry.record.fields.errorCode?.rawValue ?? entry.record.fields.outcome?.rawValue)
                    }
                    .width(min: 120)
                    TableColumn(Text(verbatim: text(.logDuration))) { entry in
                        cell(entry.record.fields.durationMs.map { "\($0) ms" })
                    }
                    .width(70)
                    TableColumn(Text(verbatim: text(.failureTrace))) { cell($0.record.trace?.traceId.description) }
                }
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
