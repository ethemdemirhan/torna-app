import AppKit
import Core
import FileSecurity
import Localization
import Observability
import SwiftUI
import ToolPlan

/// One window for every tool: a preview, the settings of the tool, and Save.
struct ToolWindow: View {
    @Bindable var editor: ToolEditor
    let language: LanguageModel
    let save: (ToolPlan, [URL], String?) -> Void
    let close: () -> Void
    @Environment(\.undoManager) var undo
    @FocusState var hasMediaKeys: Bool
    @State var selectedMark: MediaMark?
    @State private var rendered: CGImage?
    @State private var style = MarkStyle()
    @State private var pendingMark: Annotation?
    @State private var stroke: [UnitPoint2D] = []
    @State private var pendingArea: UnitRect?
    @State private var cropDrag: CropDrag?
    @State private var shape = CropShape.free
    @State var redaction = Redaction.Style.solid
    @State private var typedPassword = ""

    struct MarkStyle: Equatable {
        enum Kind: String, CaseIterable { case arrow, pen, rectangle, ellipse, highlight, text }
        var kind = Kind.arrow
        var color = PlanColor(red: 0.9, green: 0.1, blue: 0.1)
        var width = 0.006
        var text = ""
    }

    enum CropShape: String, CaseIterable {
        case free, original, square, fourThree, threeTwo, wide
        var ratio: Double? {
            switch self {
            case .free, .original: nil
            case .square: 1
            case .fourThree: 4.0 / 3
            case .threeTwo: 3.0 / 2
            case .wide: 16.0 / 9
            }
        }
    }

    var text: Translator { language.text }
    private var hasCanvas: Bool { editor.hasTimeline || [.edit, .crop, .annotate, .frame, .collage, .redact].contains(editor.tool) }

    var body: some View {
        VStack(spacing: 0) {
            if editor.needsPassword { passwordForm } else if let failure = editor.failure {
                ContentUnavailableView(
                    text(editor.tool.title), systemImage: editor.tool.symbol, description: Text(verbatim: text.explanation(failure)))
            } else if editor.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { content }
            Divider()
            footer
        }
        .frame(minWidth: hasCanvas || editor.tool == .organize ? 780 : 460, minHeight: hasCanvas || editor.tool == .organize ? 500 : 380)
        .environment(\.locale, language.selection.locale)
        .task { await editor.load() }
        .task(id: RenderKey(draft: editor.draft, mark: pendingMark, area: pendingArea, count: editor.pictures.count)) { await render() }
    }

    private var footer: some View {
        HStack {
            if !editor.isShowingOnly {
                Button { undo?.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .help(text(.menuUndo)).accessibilityLabel(text(.menuUndo))
                Button { undo?.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .help(text(.menuRedo)).accessibilityLabel(text(.menuRedo))
                Text(verbatim: text(.toolNewFileNote)).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(text(editor.isShowingOnly ? .failureClose : .exportCancel), action: close).keyboardShortcut(.cancelAction)
            if !editor.isShowingOnly {
                Button(text(.toolSave)) { saveNow() }
                    .keyboardShortcut(.defaultAction).disabled(editor.plan == nil)
            }
        }
        .padding(12)
    }

    private func saveNow() {
        guard let plan = editor.plan else { return }
        save(plan, editor.draft.files, editor.password)
        close()
    }

    @ViewBuilder private var content: some View {
        switch editor.tool {
        case _ where editor.hasTimeline: mediaEditor
        case .edit, .crop, .annotate, .frame, .collage, .redact:
            HStack(spacing: 0) {
                canvas
                Divider()
                Form { controls }.formStyle(.grouped).frame(width: 290)
            }
        case .organize: organizer
        case .readQR: codes
        default: Form { controls }.formStyle(.grouped)
        }
    }

    private var passwordForm: some View {
        PasswordForm(text: text, isWrong: editor.failure == .pdfPasswordWrong, password: $typedPassword) {
            let password = typedPassword
            typedPassword = ""
            Task { await editor.unlock(with: password) }
        }
    }

    // MARK: Preview

    private struct RenderKey: Equatable {
        let draft: ToolDraft
        let mark: Annotation?
        let area: UnitRect?
        let count: Int
    }

    private func render() async {
        let draft = editor.draft
        let plan: ToolPlan? = switch editor.tool {
        case .edit: { var edit = draft.edit; edit.longerSide = nil; return .edit(edit) }()
        case .annotate: draft.marks.isEmpty && pendingMark == nil ? nil : .annotate(draft.marks + [pendingMark].compactMap(\.self))
        case .frame: .frame(draft.frame)
        case .collage: .collage(draft.collage)
        case .redact: draft.redactions.isEmpty ? nil : .redact(draft.redactions)
        default: nil
        }
        guard let plan else { rendered = nil; return }
        let result = await ToolEditor.render(plan, orderedPictures)
        if !Task.isCancelled { rendered = result }
    }

    /// Pictures were loaded in the original order, the user may have moved the files since.
    private var orderedPictures: [CGImage] {
        guard editor.tool == .collage else { return editor.pictures }
        return editor.draft.files.compactMap { file in
            editor.loadedFiles.firstIndex(of: file).flatMap { editor.pictures.indices.contains($0) ? editor.pictures[$0] : nil }
        }
    }

    @ViewBuilder private var canvas: some View {
        if let image = rendered ?? editor.pictures.first {
            ToolCanvas(label: text(.filePreview), drag: dragHandler(CGSize(width: image.width, height: image.height))) {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } overlay: { size in
                switch editor.tool {
                case .crop: CropOverlay(area: editor.draft.crop, size: size)
                case .redact: pendingOutline(size)
                default: EmptyView()
                }
            }
            .focusable(editor.tool == .crop)
            .onMoveCommand { nudge($0) }
        }
    }

    @ViewBuilder func pendingOutline(_ size: CGSize) -> some View {
        if let area = pendingArea {
            Rectangle().strokeBorder(.red, lineWidth: 2)
                .frame(width: area.width * size.width, height: area.height * size.height)
                .offset(x: area.x * size.width, y: area.y * size.height)
        }
    }

    /// `picture` is the size in pixels.
    func dragHandler(_ picture: CGSize) -> ((UnitPoint2D, UnitPoint2D, Bool, CGSize) -> Void)? {
        switch editor.tool {
        case .crop: { cropMoved($0, $1, $2, $3, picture) }
        case .redact: { start, point, isEnded, _ in
            pendingArea = UnitRect(from: start, to: point)
            guard isEnded else { return }
            if let area = pendingArea, area.width > 0.002, area.height > 0.002 {
                if editor.isMedia { addArea(area) } else { editor.change(undo) { $0.redactions.append(Redaction(area: area, style: redaction)) } }
            }
            pendingArea = nil
        }
        case .annotate: { start, point, isEnded, _ in mark(start, point, isEnded) }
        default: nil
        }
    }

    private func cropMoved(_ start: UnitPoint2D, _ point: UnitPoint2D, _ isEnded: Bool, _ size: CGSize, _ picture: CGSize) {
        if cropDrag == nil {
            editor.begin()
            cropDrag = CropDrag(editor.draft.crop, at: start, reach: (12 / size.width, 12 / size.height))
        }
        let area = editor.draft.crop
        let ratio = unitRatio(picture) ?? (NSEvent.modifierFlags.contains(.shift) ? area.width / max(area.height, 0.001) : nil)
        if let cropDrag, start != point { editor.draft.crop = cropDrag.area(to: point, ratio: ratio) }
        guard isEnded else { return }
        cropDrag = nil
        editor.end(undo)
    }

    /// The chosen shape, measured in fractions of this picture.
    private func unitRatio(_ picture: CGSize) -> Double? {
        if shape == .original { return 1 }
        return shape.ratio.map { $0 * picture.height / max(picture.width, 1) }
    }

    private var pictureSize: CGSize? {
        if let media = editor.media { return CGSize(width: media.width, height: media.height) }
        return editor.pictures.first.map { CGSize(width: $0.width, height: $0.height) }
    }

    /// Arrow keys move the crop area.
    private func nudge(_ direction: MoveCommandDirection) {
        guard editor.tool == .crop else { return }
        editor.change(undo) { draft in
            let step = 0.01
            switch direction {
            case .left: draft.crop.x = max(0, draft.crop.x - step)
            case .right: draft.crop.x = min(1 - draft.crop.width, draft.crop.x + step)
            case .up: draft.crop.y = max(0, draft.crop.y - step)
            case .down: draft.crop.y = min(1 - draft.crop.height, draft.crop.y + step)
            @unknown default: break
            }
        }
    }

    private func mark(_ start: UnitPoint2D, _ point: UnitPoint2D, _ isEnded: Bool) {
        let area = UnitRect(from: start, to: point)
        let hasSize = area.width > 0.002 || area.height > 0.002
        if style.kind == .pen, stroke.count < ToolPlan.maximumPoints, stroke.last != point { stroke.append(point) }
        let shape: Annotation.Shape? = switch style.kind {
        case .arrow: hasSize ? .arrow(from: start, to: point) : nil
        case .pen: stroke.count > 1 ? .line(stroke) : nil
        case .rectangle: area.width > 0 && area.height > 0 ? .rectangle(area) : nil
        case .ellipse: area.width > 0 && area.height > 0 ? .ellipse(area) : nil
        case .highlight: area.width > 0 && area.height > 0 ? .highlight(area) : nil
        case .text: style.text.isEmpty ? nil : .text(style.text, at: point, size: min(1, style.width * 8))
        }
        pendingMark = shape.map { Annotation(shape: $0, color: style.color, lineWidth: style.width) }
        guard isEnded else { return }
        if let mark = pendingMark { editor.change(undo) { $0.marks.append(mark) } }
        pendingMark = nil
        stroke = []
    }

    // MARK: Settings of the tools

    @ViewBuilder private var controls: some View {
        switch editor.tool {
        case .compress: compressControls
        case .metadata: metadataControls
        case .edit: editControls
        case .crop: cropControls
        case .annotate: annotateControls
        case .frame:
            slider(.toolWidth, \.frame.width, 0...0.4)
            slider(.toolCorners, \.frame.cornerRadius, 0...0.5)
            color(.toolColor, \.frame.color)
        case .collage:
            Stepper(value: step(\.collage.columns), in: 1...min(20, max(1, editor.draft.files.count))) {
                Text(verbatim: "\(text(.toolColumns)): \(editor.draft.collage.columns)")
            }
            slider(.toolSpacing, \.collage.spacing, 0...0.3)
            color(.toolBackground, \.collage.background)
            order
        case .redact: redactControls
        case .imagesToPDF:
            Picker(selection: step(\.paper)) {
                Text(verbatim: text(.paperImage)).tag(PagePaper.fitImage)
                Text(verbatim: "A4").tag(PagePaper.a4)
                Text(verbatim: "Letter").tag(PagePaper.letter)
            } label: { Text(verbatim: text(.toolPaper)) }
            order
        case .merge: order
        case .join:
            order
            note(.joinNote)
        case .split: splitControls
        case .speed: speedControls
        case .mute: note(.muteNote)
        case .normalize: loudnessControls
        case .channels: channelControls
        case .audioToVideo: soundPictureControls
        case .organize, .readQR, .extractArchive, .trim, .snapshot: EmptyView()
        }
    }

    @ViewBuilder private var compressControls: some View {
        if editor.format != .pdf {
            Picker(selection: step(\.usesTarget)) {
                Text(verbatim: text(.toolQuality)).tag(false)
                Text(verbatim: text(.toolTargetSize)).tag(true)
            } label: { Text(verbatim: text(.toolMethod)) }.pickerStyle(.segmented)
        } else {
            note(.compressPDFNote)
            Toggle(isOn: step(\.usesTarget)) { Text(verbatim: text(.toolTargetSize)) }
        }
        if editor.draft.usesTarget {
            TextField(value: $editor.draft.targetKilobytes, format: .number) { Text(verbatim: text(.toolKilobytes)) }
        } else if editor.format != .pdf {
            slider(.toolQuality, \.quality, 0.1...1)
        }
        if editor.draft.files.contains(where: { ["png", "tiff", "tif", "bmp"].contains($0.pathExtension.lowercased()) }) { note(.compressPNGNote) }
        if editor.format == .wav || editor.format == .aiff { note(.compressSoundNote) }
    }

    @ViewBuilder private var metadataControls: some View {
        if let report = editor.report {
            if report.hasLocation {
                Section {
                    Label(text(.metadataLocation), systemImage: "location.fill").foregroundStyle(.orange)
                    Toggle(isOn: step(\.removesLocation)) { Text(verbatim: text(.metadataRemoveLocation)) }
                }
            }
            Section {
                Toggle(isOn: Binding(get: { editor.draft.removesAll }, set: { isOn in
                    editor.change(undo) {
                        $0.removesAll = isOn
                        $0.fields = isOn ? [:] : report.fields
                    }
                })) { Text(verbatim: text(.metadataRemoveAll)) }
                ForEach(MetadataField.allCases.filter { isStored($0) }, id: \.self) { field in
                    TextField(text: Binding(get: { editor.draft.fields[field] ?? "" }, set: { editor.draft.fields[field] = $0 })) {
                        Text(verbatim: text(field.title))
                    }
                }
            }
            Section {
                if report.entries.isEmpty { note(.metadataEmpty) }
                ForEach(Array(report.entries.enumerated()), id: \.offset) { _, entry in
                    LabeledContent { Text(verbatim: entry.value).textSelection(.enabled).lineLimit(4) } label: { Text(verbatim: entry.name) }
                        .font(.callout)
                }
            } header: { Text(verbatim: text(.metadataFound)) }
        }
    }

    /// PDF has no copyright field, MP4 and M4A have no keywords.
    private func isStored(_ field: MetadataField) -> Bool {
        switch editor.format {
        case .pdf: field != .copyright
        case .mp4, .m4a: field != .keywords
        default: true
        }
    }

    @ViewBuilder private var editControls: some View {
        Section {
            HStack {
                iconButton(.editTurnLeft, "rotate.left", "l") { $0.edit.quarterTurns = ($0.edit.quarterTurns + 3) % 4 }
                iconButton(.editTurnRight, "rotate.right", "r") { $0.edit.quarterTurns = ($0.edit.quarterTurns + 1) % 4 }
                // Flips come before the rotation, so a turned picture swaps them.
                iconButton(.editFlipHorizontal, "arrow.left.and.right", "h", [.command, .shift]) {
                    if $0.edit.quarterTurns % 2 == 0 { $0.edit.flipsHorizontally.toggle() } else { $0.edit.flipsVertically.toggle() }
                }
                iconButton(.editFlipVertical, "arrow.up.and.down", "v", [.command, .shift]) {
                    if $0.edit.quarterTurns % 2 == 0 { $0.edit.flipsVertically.toggle() } else { $0.edit.flipsHorizontally.toggle() }
                }
            }
            TextField(value: $editor.draft.edit.longerSide, format: .number, prompt: Text(verbatim: text(.editOriginalSize))) {
                Text(verbatim: text(.editLongerSide))
            }
        }
        Section {
            slider(.editExposure, \.edit.exposure, -1...1)
            slider(.editContrast, \.edit.contrast, -1...1)
            slider(.editSaturation, \.edit.saturation, -1...1)
            slider(.editWarmth, \.edit.warmth, -1...1)
        }
        Button(text(.toolReset)) { editor.change(undo) { $0.edit = ImageEdit() } }.disabled(editor.draft.edit == ImageEdit())
    }

    @ViewBuilder var cropControls: some View {
        Picker(selection: Binding(get: { shape }, set: { choose($0) })) {
            ForEach(CropShape.allCases, id: \.self) { shape in Text(verbatim: name(shape)).tag(shape) }
        } label: { Text(verbatim: text(.cropShape)) }
        AreaFields(area: editor.draft.crop, labels: areaLabels) { area in editor.change(undo) { $0.crop = area } }
        note(.cropNote)
        Button(text(.toolReset)) { editor.change(undo) { $0.crop = .full } }.disabled(editor.draft.crop == .full)
    }

    var areaLabels: [String] { [text(.areaLeft), text(.areaTop), text(.areaWidth), text(.areaHeight)] }

    private func name(_ shape: CropShape) -> String {
        switch shape {
        case .free: text(.cropFree)
        case .original: text(.cropOriginal)
        case .square: "1:1"
        case .fourThree: "4:3"
        case .threeTwo: "3:2"
        case .wide: "16:9"
        }
    }

    private func choose(_ new: CropShape) {
        shape = new
        guard let picture = pictureSize, let ratio = unitRatio(picture) else { return }
        editor.change(undo) { $0.crop = CropDrag.centred(ratio: ratio) }
    }

    @ViewBuilder private var annotateControls: some View {
        Picker(selection: $style.kind) {
            ForEach(MarkStyle.Kind.allCases, id: \.self) { kind in
                Label { Text(verbatim: text(kind.title)) } icon: { Image(systemName: kind.symbol) }.tag(kind)
            }
        } label: { Text(verbatim: text(.markKind)) }.pickerStyle(.inline)
        if style.kind == .text {
            TextField(text: $style.text) { Text(verbatim: text(.markText)) }
            note(.markTextNote)
        }
        ColorPicker(selection: Binding(get: { style.color.color }, set: { style.color = PlanColor($0) }), supportsOpacity: false) {
            Text(verbatim: text(.toolColor))
        }
        LabeledContent { Slider(value: $style.width, in: 0.002...0.04) } label: { Text(verbatim: text(.toolWidth)) }
        Button(text(.toolReset)) { editor.change(undo) { $0.marks = [] } }.disabled(editor.draft.marks.isEmpty)
    }

    @ViewBuilder func redactStyle(usesWeakStyle: Bool) -> some View {
        Picker(selection: $redaction) {
            Text(verbatim: text(.redactSolid)).tag(Redaction.Style.solid)
            Text(verbatim: text(.redactPixelate)).tag(Redaction.Style.pixelate)
            Text(verbatim: text(.redactBlur)).tag(Redaction.Style.blur)
        } label: { Text(verbatim: text(.toolMethod)) }
        if redaction != .solid || usesWeakStyle {
            Label(text(.redactWarning), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var redactControls: some View {
        Section {
            redactStyle(usesWeakStyle: editor.draft.redactions.contains { $0.style != .solid })
            note(.redactNote)
        }
        Section {
            Button(text(.redactAdd)) {
                editor.change(undo) {
                    $0.redactions.append(Redaction(area: UnitRect(x: 0.35, y: 0.4, width: 0.3, height: 0.2), style: redaction))
                }
            }
            if let last = editor.draft.redactions.last {
                AreaFields(area: last.area, labels: areaLabels) { area in
                    editor.change(undo) { $0.redactions[$0.redactions.count - 1].area = area }
                }
                Button(text(.redactRemoveLast)) { editor.change(undo) { $0.redactions.removeLast() } }
            }
        }
    }

    @ViewBuilder private var splitControls: some View {
        LabeledContent { Text(verbatim: String(editor.pictures.count)) } label: { Text(verbatim: text(.splitPages)) }
        Picker(selection: step(\.splitsByRange)) {
            Text(verbatim: text(.splitEvery)).tag(false)
            Text(verbatim: text(.splitRanges)).tag(true)
        } label: { Text(verbatim: text(.toolMethod)) }.pickerStyle(.segmented)
        if editor.draft.splitsByRange {
            TextField(text: $editor.draft.ranges, prompt: Text(verbatim: "1-3, 5")) { Text(verbatim: text(.splitRanges)) }
            note(.splitRangesNote)
        } else {
            Stepper(value: step(\.every), in: 1...max(1, editor.pictures.count)) {
                Text(verbatim: "\(text(.splitPerFile)): \(editor.draft.every)")
            }
        }
    }

    private var order: some View {
        Section {
            ForEach(Array(editor.draft.files.enumerated()), id: \.element) { index, file in
                HStack {
                    Text(verbatim: "\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                    Text(verbatim: file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    moveButton(.orderEarlier, "chevron.up", isOff: index == 0) { $0.files.swapAt(index, index - 1) }
                    moveButton(.orderLater, "chevron.down", isOff: index == editor.draft.files.count - 1) { $0.files.swapAt(index, index + 1) }
                }
                .buttonStyle(.borderless)
            }
        } header: { Text(verbatim: text(.toolOrder)) }
    }

    // MARK: Pages and codes

    private var organizer: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                ForEach(Array(editor.draft.pages.enumerated()), id: \.element.id) { index, page in
                    VStack(spacing: 6) {
                        Image(decorative: editor.pictures[page.plan.number - 1], scale: 1).resizable().scaledToFit()
                            .rotationEffect(.degrees(Double(page.plan.quarterTurns) * 90))
                            .frame(width: 130, height: 130)
                            .draggable(page.id.uuidString)
                        Text(verbatim: text(.organizePage, String(page.plan.number))).font(.callout)
                        HStack {
                            moveButton(.orderEarlier, "chevron.left", isOff: index == 0) { $0.pages.swapAt(index, index - 1) }
                            moveButton(.editTurnRight, "rotate.right") { $0.pages[index].plan.quarterTurns = ($0.pages[index].plan.quarterTurns + 1) % 4 }
                            moveButton(.organizeRemove, "trash", isOff: editor.draft.pages.count == 1) { $0.pages.remove(at: index) }
                            moveButton(.orderLater, "chevron.right", isOff: index == editor.draft.pages.count - 1) { $0.pages.swapAt(index, index + 1) }
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text(verbatim: text(.organizePage, String(page.plan.number))))
                    .dropDestination(for: String.self) { items, _ in
                        guard let id = items.first, let from = editor.draft.pages.firstIndex(where: { $0.id.uuidString == id }), from != index
                        else { return false }
                        editor.change(undo) { $0.pages.insert($0.pages.remove(at: from), at: index) }
                        return true
                    }
                }
            }
            .padding(16)
        }
    }

    private var codes: some View {
        Form {
            ForEach(Array((editor.report?.entries ?? []).enumerated()), id: \.offset) { _, entry in
                Section {
                    // Plain text on purpose: a code is never opened, not even when it holds a link.
                    Text(verbatim: entry.value).textSelection(.enabled).font(.body.monospaced())
                    Button(text(.menuCopy)) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.value, forType: .string)
                    }
                }
            }
            note(.codeNote)
        }
        .formStyle(.grouped)
    }

    // MARK: Building blocks

    /// Every change through this binding is one undo step.
    func step<Value: Sendable>(_ path: WritableKeyPath<ToolDraft, Value> & Sendable) -> Binding<Value> {
        Binding(get: { editor.draft[keyPath: path] }, set: { value in editor.change(undo) { $0[keyPath: path] = value } })
    }

    func slider(_ title: TextKey, _ path: WritableKeyPath<ToolDraft, Double> & Sendable, _ range: ClosedRange<Double>) -> some View {
        LabeledContent {
            Slider(value: Binding(get: { editor.draft[keyPath: path] }, set: { editor.draft[keyPath: path] = $0 }), in: range) { isEditing in
                if isEditing { editor.begin() } else { editor.end(undo) }
            }
            .accessibilityLabel(text(title))
        } label: { Text(verbatim: text(title)) }
    }

    func color(_ title: TextKey, _ path: WritableKeyPath<ToolDraft, PlanColor> & Sendable) -> some View {
        ColorPicker(selection: Binding(
            get: { editor.draft[keyPath: path].color }, set: { color in editor.change(undo) { $0[keyPath: path] = PlanColor(color) } }
        ), supportsOpacity: false) { Text(verbatim: text(title)) }
    }

    private func iconButton(
        _ title: TextKey, _ symbol: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command,
        _ body: @escaping (inout ToolDraft) -> Void
    ) -> some View {
        Button { editor.change(undo, body) } label: { Image(systemName: symbol) }
            .keyboardShortcut(key, modifiers: modifiers).help(text(title)).accessibilityLabel(text(title))
    }

    func moveButton(_ title: TextKey, _ symbol: String, isOff: Bool = false, _ body: @escaping (inout ToolDraft) -> Void) -> some View {
        Button { editor.change(undo, body) } label: {
            // The symbols alone are too small to hit.
            Image(systemName: symbol).frame(width: 24, height: 22).contentShape(Rectangle())
        }
            .disabled(isOff).help(text(title)).accessibilityLabel(text(title))
    }

    func note(_ key: TextKey) -> some View { Text(verbatim: text(key)).font(.callout).foregroundStyle(.secondary) }
}

struct PasswordForm: View {
    let text: Translator
    let isWrong: Bool
    @Binding var password: String
    let unlock: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.doc").font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(verbatim: text(isWrong ? .passwordWrong : .passwordNeeded)).font(.headline)
            SecureField(text: $password) { Text(verbatim: text(.passwordField)) }.frame(width: 240).onSubmit(submit)
            Text(verbatim: text(.passwordNote)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(text(.passwordUnlock), action: submit).disabled(password.isEmpty)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func submit() { if !password.isEmpty { unlock() } }
}

/// Asked after a conversion met a protected PDF.
struct PasswordPrompt: View {
    let language: LanguageModel
    let names: [String]
    let isWrong: Bool
    let unlock: (String) -> Void
    let close: () -> Void
    @State private var password = ""

    var body: some View {
        VStack(spacing: 0) {
            PasswordForm(text: language.text, isWrong: isWrong, password: $password) {
                unlock(password)
                password = ""
                close()
            }
            Text(verbatim: names.joined(separator: ", ")).lineLimit(2).truncationMode(.middle).padding(.horizontal, 20)
            Button(language.text(.exportCancel), action: close).keyboardShortcut(.cancelAction).padding(12)
        }
        .frame(width: 400, height: 310)
        .environment(\.locale, language.selection.locale)
    }
}

extension ToolWindow.MarkStyle.Kind {
    var title: TextKey {
        switch self {
        case .arrow: .markArrow
        case .pen: .markPen
        case .rectangle: .markRectangle
        case .ellipse: .markEllipse
        case .highlight: .markHighlight
        case .text: .markText
        }
    }

    var symbol: String {
        switch self {
        case .arrow: "arrow.up.right"
        case .pen: "scribble"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .highlight: "highlighter"
        case .text: "textformat"
        }
    }
}

extension MetadataField {
    var title: TextKey {
        switch self {
        case .title: .metadataTitle
        case .author: .metadataAuthor
        case .description: .metadataDescription
        case .copyright: .metadataCopyright
        case .keywords: .metadataKeywords
        }
    }
}
