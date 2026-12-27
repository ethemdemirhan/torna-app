import AppKit
import Core
import FileSecurity
import Localization
import Observability
import SwiftUI
import Wheel

struct MainView: View {
    let language: LanguageModel
    let activity: ActivityModel
    let choose: () -> Void
    let open: ([URL]) -> Void
    let preview: PreviewFile
    let wheel: WheelModel
    let run: (FileAction, [URL]) -> Void
    let showFailure: (ActivityModel.Row) -> Void

    var body: some View {
        let text = language.text
        VStack(spacing: 0) {
            if activity.rows.isEmpty {
                ContentUnavailableView(
                    text(.mainEmptyTitle), systemImage: "tray", description: Text(verbatim: text(.mainEmptyDetail, keys(text))))
                    .frame(maxHeight: .infinity)
            } else {
                List(activity.rows.reversed()) { row in
                    ActivityRow(row: row, text: text, preview: preview, run: run) { showFailure(row) }
                }
            }
            if activity.skipped > 0 {
                Label(text(.mainSkipped, String(activity.skipped)), systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).padding(8)
            }
            Divider()
            HStack {
                Button(text(.mainChoose), action: choose)
                Spacer()
                if activity.isBusy {
                    ProgressView().controlSize(.small)
                    Button(text(.mainCancel)) { activity.cancelAll() }
                }
                Button(text(.mainClear)) { activity.clearFinished() }.disabled(activity.rows.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 340)
        .dropDestination(for: URL.self) { files, _ in
            open(files.filter(\.isFileURL))
            return true
        }
        .environment(\.locale, language.selection.locale)
    }

    /// For example "Shift: Convert to, Control: File action".
    private func keys(_ text: Translator) -> String {
        WheelKind.allCases.compactMap { kind in
            wheel.keys[kind].map { "\(text($0.title)): \(text(kind.title))" }
        }.joined(separator: ", ")
    }
}

private struct ActivityRow: View {
    let row: ActivityModel.Row
    let text: Translator
    let preview: PreviewFile
    let run: (FileAction, [URL]) -> Void
    @State private var isPreviewed = false
    @State private var isSlow = false
    let showFailure: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: symbol.name).foregroundStyle(symbol.color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.output?.lastPathComponent ?? row.source.lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                Text(verbatim: status).font(.callout).foregroundStyle(.secondary)
                if row.state == .running {
                    ProgressView(value: row.progress).controlSize(.small).task(id: row.progress) { await watchProgress() }
                    if isSlow { Label(text(.jobPreparing), systemImage: "info.circle").font(.callout).foregroundStyle(.secondary) }
                }
                ForEach(row.notices, id: \.self) { notice in
                    Label(explain(notice), systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let output = row.output {
                Button { isPreviewed = true } label: { Image(systemName: "eye") }
                    .help(text(.filePreview)).accessibilityLabel(text(.filePreview))
                    .popover(isPresented: $isPreviewed) { PreviewView(file: output, loader: preview, text: text) }
                Button { NSWorkspace.shared.activateFileViewerSelecting([output]) } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help(text(.jobShowInFinder)).accessibilityLabel(text(.jobShowInFinder))
                Button { run(.copy, [output]) } label: { Image(systemName: "doc.on.doc") }
                .help(text(.jobCopyFile)).accessibilityLabel(text(.jobCopyFile))
                Button { run(.copyPath, [output]) } label: { Image(systemName: "text.quote") }
                .help(text(.jobCopyPath)).accessibilityLabel(text(.jobCopyPath))
            } else if case .finished(.failed) = row.state {
                Button(text(.jobDetails), action: showFailure)
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    /// Runs again after every step forward. Without the hint, a long first text recognition looks like a hang.
    private func watchProgress() async {
        isSlow = false
        guard case .conversion(let output) = row.kind,
              FormatCatalog.recognizesText(from: FileFormat(fileExtension: row.source.pathExtension), to: output) else { return }
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        isSlow = true
    }

    private var symbol: (name: String, color: Color) {
        switch row.state {
        case .waiting: ("clock", .secondary)
        case .running: ("arrow.triangle.2.circlepath", .accentColor)
        case .finished(.completed): ("checkmark.circle.fill", .green)
        case .finished(.cancelled): ("minus.circle", .secondary)
        case .finished(.failed): ("exclamationmark.triangle.fill", .orange)
        }
    }

    private var status: String {
        switch row.state {
        case .waiting: text(.jobWaiting)
        case .running: text(.jobRunning)
        case .finished(.completed): text(.jobCompleted)
        case .finished(.cancelled): text(.jobCancelled)
        case .finished(.failed(let code)): text.explanation(code)
        }
    }

    private func explain(_ notice: ConversionNotice) -> String {
        switch notice {
        case .containsLocation: text(.noticeLocation)
        case .transparencyFilled: text(.noticeTransparency)
        case .onlyFirstImage: text(.noticeFirstImage)
        case .metadataDropped: text(.noticeMetadata)
        case .imagesDropped(let count): text(.noticeImages, String(count))
        case .contentDropped: text(.noticeContent)
        case .textRecognized: text(.noticeRecognized)
        case .layoutSimplified: text(.noticeLayout)
        case .videoReencoded: text(.noticeReencoded)
        case .attributesDropped: text(.noticeAttributes)
        case .passwordRemoved: text(.noticePassword)
        case .bookmarksDropped: text(.noticeBookmarks)
        case .tracksDropped: text(.noticeTracks)
        case .soundReduced: text(.noticeStereo)
        case .cellsSimplified: text(.noticeCells)
        case .formulasGuarded: text(.noticeFormulas)
        case .previewOnly: text(.noticePreview)
        case .pagesAsPictures(let count): text(.noticePagePictures, String(count))
        case .animationReduced: text(.noticeAnimation)
        case .linksDropped(let count): text(.noticeLinks, String(count))
        }
    }
}

struct FailureView: View {
    let language: LanguageModel
    let rows: [ActivityModel.Row]
    let showLog: (TraceID) -> Void
    let close: () -> Void

    var body: some View {
        let text = language.text
        VStack(alignment: .leading, spacing: 12) {
            Label(text(.failureTitle), systemImage: "exclamationmark.triangle.fill").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: row.source.lastPathComponent).bold().lineLimit(1).truncationMode(.middle)
                            Text(verbatim: text.explanation(code(row)))
                            Text(verbatim: "\(text(.failureCode)): \(code(row).rawValue)").foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let trace = rows.first?.trace {
                Text(verbatim: "\(text(.failureTrace)): \(trace)").font(.callout.monospaced()).textSelection(.enabled)
                HStack {
                    Button(text(.failureCopy)) { copy(trace) }
                    Button(text(.menuShowLog)) { showLog(trace) }
                    Spacer()
                    Button(text(.failureClose), action: close).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480, height: 300)
        .environment(\.locale, language.selection.locale)
    }

    private func code(_ row: ActivityModel.Row) -> ErrorCode {
        if case .finished(.failed(let code)) = row.state { code } else { .internalError }
    }

    /// Meant for a support message, so it contains no file names.
    private func copy(_ trace: TraceID) {
        let text = language.text
        let lines = Set(rows.map(code)).sorted { $0.rawValue < $1.rawValue }
            .map { "\($0.rawValue): \(text.explanation($0))" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            (lines + ["\(text(.failureTrace)): \(trace)"]).joined(separator: "\n"), forType: .string)
    }
}

struct SettingsView: View {
    @Bindable var language: LanguageModel
    let folders: FolderAuthorizer
    @Bindable var wheel: WheelModel
    @Bindable var library: LibraryModel
    @Bindable var preferences: PreferencesModel
    @State private var pasteFolder: URL?
    @State private var outputFolder: URL?

    var body: some View {
        TabView {
            generalForm.tabItem { Label(language.text(.settingsGeneral), systemImage: "gearshape") }
            outputForm.tabItem { Label(language.text(.settingsOutput), systemImage: "square.and.arrow.down") }
            wheelForm.tabItem { Label(language.text(.settingsWheel), systemImage: "circle.hexagongrid") }
        }
        .frame(width: 520, height: 460)
        .environment(\.locale, language.selection.locale)
    }

    private var generalForm: some View {
        let text = language.text
        return Form {
            Section {
                Picker(selection: $language.selection) {
                    ForEach(AppLanguage.allCases) { Text(verbatim: $0.nativeName).tag($0) }
                } label: { Text(verbatim: text(.settingsLanguage)) }
                note(.settingsLanguageNote)
                Picker(selection: $preferences.appearance) {
                    ForEach(AppAppearance.allCases, id: \.self) { Text(verbatim: text($0.title)).tag($0) }
                } label: { Text(verbatim: text(.settingsAppearance)) }
                toggle(text(.settingsLogin), preferences.loginStatus == .enabled) { preferences.setLogin($0) }
                if preferences.loginFailed || preferences.loginStatus == .requiresApproval { note(.settingsLoginNote) }
            }
            Section {
                Toggle(isOn: $library.isEnabled) { Text(verbatim: text(.settingsHistory)) }
                note(.settingsHistoryNote)
            }
            Section {
                Picker(selection: logDays) {
                    ForEach(AppPreferences.retentionDays, id: \.self) { Text(verbatim: days($0)).tag($0) }
                } label: { Text(verbatim: text(.settingsLogDays)) }
                Picker(selection: logSize) {
                    ForEach(AppPreferences.logMegabytes, id: \.self) { Text(verbatim: "\($0) MB").tag($0) }
                } label: { Text(verbatim: text(.settingsLogSize)) }
                note(.settingsLogNote)
            }
        }
        .formStyle(.grouped)
        .onAppear { preferences.refreshLogin() }
    }

    private func days(_ count: Int) -> String {
        Duration.seconds(count * 86_400).formatted(.units(allowed: [.days], width: .wide).locale(language.selection.locale))
    }

    private var logDays: Binding<Int> {
        Binding(get: { preferences.logPolicy.retentionDays }, set: {
            preferences.setLog(.init(maximumFileBytes: preferences.logPolicy.maximumFileBytes, retentionDays: $0))
        })
    }

    private var logSize: Binding<Int> {
        Binding(get: { preferences.logPolicy.maximumFileBytes / 1_000_000 }, set: {
            preferences.setLog(.init(maximumFileBytes: $0 * 1_000_000, retentionDays: preferences.logPolicy.retentionDays))
        })
    }

    private var outputForm: some View {
        let text = language.text
        return Form {
            Section {
                LabeledContent {
                    Text(verbatim: outputFolder?.lastPathComponent ?? text(.settingsBesideOriginal))
                    if outputFolder != nil {
                        Button(text(.settingsReset)) {
                            folders.resetOutputFolder()
                            outputFolder = nil
                        }
                    }
                    Button(text(.settingsChange)) {
                        Task {
                            do { try await folders.chooseOutputFolder() } catch { outputFolder = folders.outputFolder }
                            outputFolder = folders.outputFolder
                        }
                    }
                } label: { Text(verbatim: text(.settingsOutputFolder)) }
                LabeledContent {
                    Text(verbatim: pasteFolder?.lastPathComponent ?? "–")
                    Button(text(.settingsChange)) {
                        Task {
                            // Closing the panel keeps the old folder.
                            do { pasteFolder = try await folders.choosePasteFolder() } catch { pasteFolder = folders.pasteFolder }
                        }
                    }
                } label: { Text(verbatim: text(.settingsPasteFolder)) }
            }
            Section {
                ForEach(FileFormat.allCases.filter { FormatCatalog.qualities[$0] != nil }, id: \.self) { format in
                    LabeledContent {
                        Slider(value: Binding(
                            get: { preferences.quality(format) },
                            set: { preferences.setQuality(($0 * 20).rounded() / 20, for: format) }), in: AppPreferences.qualityRange)
                            .accessibilityLabel(Text(verbatim: "\(text(.settingsQuality)) \(format.title)"))
                        Text(verbatim: percent(preferences.quality(format))).monospacedDigit().frame(width: 48, alignment: .trailing)
                    } label: { Text(verbatim: format.title) }
                }
                note(.settingsQualityNote)
                Button(text(.settingsQualityReset)) { preferences.resetQualities() }.disabled(preferences.qualities.isEmpty)
            } header: { Text(verbatim: text(.settingsQuality)) }
        }
        .formStyle(.grouped)
        .onAppear { (pasteFolder, outputFolder) = (folders.pasteFolder, folders.outputFolder) }
    }

    private func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0)).locale(language.selection.locale)) }

    private func note(_ key: TextKey) -> some View {
        Text(verbatim: language.text(key)).font(.callout).foregroundStyle(.secondary)
    }

    private var wheelForm: some View {
        let text = language.text
        return Form {
            Section {
                ForEach(WheelKind.allCases, id: \.self) { kind in
                    Picker(selection: Binding(get: { wheel.keys[kind] }, set: { wheel.keys.set($0, for: kind) })) {
                        ForEach(WheelKey.allCases, id: \.self) { Text(verbatim: text($0.title)).tag(Optional($0)) }
                        Text(verbatim: text(.keyOff)).tag(WheelKey?.none)
                    } label: { Text(verbatim: text(kind.keySetting)) }
                }
                Text(verbatim: text(.settingsKeyNote)).font(.callout).foregroundStyle(.secondary)
                Picker(selection: $wheel.size) {
                    ForEach(WheelSize.allCases, id: \.self) { Text(verbatim: text($0.title)).tag($0) }
                } label: { Text(verbatim: text(.settingsWheelSize)) }
            }
            Section {
                ForEach(Tool.allCases, id: \.self) { tool in
                    toggle(text(tool.title), !wheel.hiddenTools.contains(tool)) { wheel.show($0, tool) }
                }
            } header: { Text(verbatim: text(.settingsToolSlices)) }
            Section {
                ForEach(FileAction.allCases, id: \.self) { action in
                    toggle(text(action.title), !wheel.hiddenActions.contains(action)) { wheel.show($0, action) }
                }
                Text(verbatim: text(.settingsAirDropNote)).font(.callout).foregroundStyle(.secondary)
            } header: { Text(verbatim: text(.settingsActionSlices)) }
            Section {
                ForEach(FormatCatalog.anyOutputs(for: FileFormat.allCases), id: \.self) { format in
                    toggle(format.title, !wheel.hiddenFormats.contains(format)) { wheel.show($0, format) }
                }
            } header: { Text(verbatim: text(.settingsFormatSlices)) }
        }
        .formStyle(.grouped)
    }

    private func toggle(_ title: String, _ isOn: Bool, _ change: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { change($0) })) { Text(verbatim: title) }
    }
}
