import Localization
import SwiftUI
import ToolPlan

/// What the timeline and the I and O keys change in Redact.
enum MediaMark: Hashable { case area(Int), silence(Int) }

/// The parts of the tool window that only movies and sounds have.
extension ToolWindow {
    /// Files with a timeline. The other tools for media only have settings.
    @ViewBuilder var mediaEditor: some View {
        if let player = editor.player, let facts = editor.media {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if facts.width > 0 { screen(player, facts) } else { soundScreen }
                    Divider()
                    Form { mediaControls(player, facts) }.formStyle(.grouped).frame(width: 290)
                }
                Divider()
                transport(player, facts)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($hasMediaKeys)
            .onKeyPress(phases: [.down, .repeat]) { press(player, facts, $0) }
            .onAppear { hasMediaKeys = true }
            .onDisappear { player.pause() }
            .onChange(of: editor.draft, initial: true) {
                prepare(player)
                // Undo can take away what is selected.
                if let mark = selectedMark, !marks.contains(mark) { selectedMark = marks.last }
            }
        }
    }

    private func prepare(_ player: MediaPlayer) {
        player.range = editor.tool == .trim ? editor.draft.span : TimeSpan(start: 0, end: player.seconds)
        player.silences = editor.draft.silences
        player.speed = editor.tool == .speed ? editor.draft.speed : 1
        if player.isPlaying, player.player.rate != Float(player.speed) { player.player.rate = Float(player.speed) }
    }

    // MARK: Picture

    private func screen(_ player: MediaPlayer, _ facts: MediaFacts) -> some View {
        let size = CGSize(width: facts.width, height: facts.height)
        return ToolCanvas(label: text(.filePreview), drag: dragHandler(size)) {
            PlayerSurface(player: player.player).aspectRatio(size, contentMode: .fit)
        } overlay: { shown in
            if editor.tool == .crop { CropOverlay(area: editor.draft.crop, size: shown) }
            if editor.tool == .redact {
                ForEach(Array(editor.draft.areas.enumerated()), id: \.offset) { index, mark in
                    if player.time >= mark.span.start, player.time < mark.span.end {
                        let area = mark.redaction.area
                        cover(mark.redaction.style)
                            .overlay { if selectedMark == .area(index) { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) } }
                            .frame(width: area.width * shown.width, height: area.height * shown.height)
                            .offset(x: area.x * shown.width, y: area.y * shown.height)
                    }
                }
                pendingOutline(shown)
            }
        }
    }

    /// Only a hint for blur and mosaic. The result is made by the service.
    @ViewBuilder private func cover(_ style: Redaction.Style) -> some View {
        if style == .solid { Rectangle().fill(.black) } else { Rectangle().fill(.ultraThinMaterial) }
    }

    private var soundScreen: some View {
        Group {
            if let picture = editor.pictures.first {
                Image(decorative: picture, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    func addArea(_ area: UnitRect) {
        guard let player = editor.player else { return }
        player.pause()
        // From here to the end. Most things that must be hidden stay in the picture for a while.
        let start = min(player.time, max(0, player.seconds - TimeSpan.minimumSeconds))
        editor.change(undo) {
            $0.areas.append(TimedRedaction(Redaction(area: area, style: redaction), during: TimeSpan(start: start, end: player.seconds)))
        }
        selectedMark = .area(editor.draft.areas.count - 1)
    }

    // MARK: Playing

    private func transport(_ player: MediaPlayer, _ facts: MediaFacts) -> some View {
        VStack(spacing: 8) {
            MediaTimeline(
                seconds: facts.seconds, time: player.time, span: activeSpan, others: otherSpans, cuts: editor.tool == .split ? editor.draft.cuts : [],
                waveform: editor.pictures.first, label: text(.mediaTimeline)
            ) { moved($0, to: $1, isEnded: $2, player) }
            HStack(spacing: 10) {
                playButton(.mediaBack, "gobackward") { player.seek(to: player.time - 1) }
                playButton(player.isPlaying ? .mediaPause : .mediaPlay, player.isPlaying ? "pause.fill" : "play.fill") { player.toggle() }
                playButton(.mediaForward, "goforward") { player.seek(to: player.time + 1) }
                Text(verbatim: "\(TimeText.string(player.time)) / \(TimeText.string(facts.seconds))").monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                if activeSpan != nil {
                    Button(text(.mediaSetStart)) { setEdge(.start, player.time) }
                    Button(text(.mediaSetEnd)) { setEdge(.end, player.time) }
                }
                if editor.tool == .split { Button(text(.mediaCutHere)) { cut(player) } }
            }
        }
        .padding(12)
    }

    private func playButton(_ title: TextKey, _ symbol: String, _ body: @escaping () -> Void) -> some View {
        Button {
            body()
            hasMediaKeys = true
        } label: { Image(systemName: symbol).frame(width: 26, height: 22).contentShape(Rectangle()) }
            .buttonStyle(.borderless).help(text(title)).accessibilityLabel(text(title))
    }

    private func press(_ player: MediaPlayer, _ facts: MediaFacts, _ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
        // With Shift one frame, otherwise one second.
        let step = press.modifiers.contains(.shift) ? 1 / max(facts.framesPerSecond, 10) : 1
        switch press.key {
        case .space: if press.phase == .down { player.toggle() }
        case .leftArrow: player.seek(to: player.time - step)
        case .rightArrow: player.seek(to: player.time + step)
        default:
            // The key itself, because Shift, Caps Lock and the Turkish keyboard change the letter.
            switch press.characters.lowercased(with: Locale(identifier: "en_US")) {
            case "i", "ı", "i̇": setEdge(.start, player.time)
            case "o": setEdge(.end, player.time)
            default: return .ignored
            }
        }
        return .handled
    }

    // MARK: Changing the marked part

    private var activeSpan: TimeSpan? {
        switch editor.tool {
        case .trim: return editor.draft.span
        case .redact:
            switch selectedMark {
            case .area(let index): return editor.draft.areas.indices.contains(index) ? editor.draft.areas[index].span : nil
            case .silence(let index): return editor.draft.silences.indices.contains(index) ? editor.draft.silences[index] : nil
            case nil: return nil
            }
        default: return nil
        }
    }

    private var otherSpans: [TimeSpan] {
        guard editor.tool == .redact else { return [] }
        return editor.draft.areas.map(\.span) + editor.draft.silences
    }

    private func write(_ span: TimeSpan, to draft: inout ToolDraft) {
        switch selectedMark {
        case _ where editor.tool == .trim: draft.span = span
        case .area(let index): if draft.areas.indices.contains(index) { draft.areas[index].span = span }
        case .silence(let index): if draft.silences.indices.contains(index) { draft.silences[index] = span }
        case nil: break
        }
    }

    private func edge(_ handle: MediaTimeline.Handle, _ value: Double) -> TimeSpan? {
        guard let span = activeSpan, let seconds = editor.media?.seconds else { return nil }
        return handle == .start ? TimelineEdit.setStart(value, of: span, seconds: seconds) : TimelineEdit.setEnd(value, of: span, seconds: seconds)
    }

    private func setEdge(_ handle: MediaTimeline.Handle, _ value: Double) {
        guard let span = edge(handle, value) else { return }
        editor.change(undo) { write(span, to: &$0) }
    }

    private func moved(_ handle: MediaTimeline.Handle, to value: Double, isEnded: Bool, _ player: MediaPlayer) {
        hasMediaKeys = true
        player.seek(to: value)
        guard handle != .playhead else { return }
        // The whole drag is one step for undo.
        editor.begin()
        if let span = edge(handle, value) { write(span, to: &editor.draft) }
        if isEnded { editor.end(undo) }
    }

    private func cut(_ player: MediaPlayer) {
        let cuts = TimelineEdit.adding(player.time, to: editor.draft.cuts, seconds: player.seconds)
        editor.change(undo) { $0.cuts = cuts }
    }

    // MARK: Settings

    @ViewBuilder private func mediaControls(_ player: MediaPlayer, _ facts: MediaFacts) -> some View {
        switch editor.tool {
        case .trim:
            spanFields
            LabeledContent { Text(verbatim: TimeText.string(editor.draft.span.seconds)) } label: { Text(verbatim: text(.mediaLength)) }
            note(.mediaKeysNote)
        case .crop: cropControls
        case .speed: speedControls
        case .split:
            Section {
                if editor.draft.cuts.isEmpty { note(.splitMediaNote) }
                ForEach(Array(editor.draft.cuts.enumerated()), id: \.element) { index, cut in
                    HStack {
                        Text(verbatim: TimeText.string(cut)).monospacedDigit()
                        Spacer()
                        moveButton(.mediaRemoveMark, "trash") { $0.cuts.remove(at: index) }
                    }
                    .buttonStyle(.borderless)
                }
            } header: { Text(verbatim: text(.mediaCuts)) }
            LabeledContent { Text(verbatim: String(editor.draft.cuts.count + 1)) } label: { Text(verbatim: text(.mediaParts)) }
        case .snapshot:
            LabeledContent { Text(verbatim: TimeText.string(player.time)).monospacedDigit() } label: { Text(verbatim: text(.mediaMoment)) }
            note(.snapshotNote)
        case .redact: mediaRedactControls(player, facts)
        default: EmptyView()
        }
    }

    @ViewBuilder var speedControls: some View {
        slider(.mediaSpeed, \.speed, ToolPlan.speeds)
        LabeledContent { Text(verbatim: "\(editor.draft.speed.formatted(.number.precision(.fractionLength(2)).locale(language.selection.locale)))×") } label: {
            Picker(selection: step(\.speed)) {
                ForEach([0.5, 1, 1.5, 2, 3], id: \.self) { Text(verbatim: "\($0.formatted(.number.locale(language.selection.locale)))×").tag($0) }
                // The slider stops between the usual values as well.
                if ![0.5, 1, 1.5, 2, 3].contains(editor.draft.speed) { Text(verbatim: "–").tag(editor.draft.speed) }
            } label: { Text(verbatim: text(.mediaSpeed)) }.labelsHidden()
        }
        note(.speedNote)
    }

    @ViewBuilder private var spanFields: some View {
        if let span = activeSpan {
            TimeField(label: text(.mediaStart), seconds: span.start) { setEdge(.start, $0) }
            TimeField(label: text(.mediaEnd), seconds: span.end) { setEdge(.end, $0) }
        }
    }

    @ViewBuilder private func mediaRedactControls(_ player: MediaPlayer, _ facts: MediaFacts) -> some View {
        Section {
            if facts.width > 0 {
                redactStyle(usesWeakStyle: editor.draft.areas.contains { $0.redaction.style != .solid })
                Button(text(.redactAdd)) { addArea(UnitRect(x: 0.35, y: 0.4, width: 0.3, height: 0.2)) }
            }
            if facts.hasSound {
                Button(text(.mediaAddSilence)) {
                    let start = min(player.time, max(0, player.seconds - TimeSpan.minimumSeconds))
                    editor.change(undo) { $0.silences.append(TimeSpan(start: start, end: min(player.seconds, start + 1))) }
                    selectedMark = .silence(editor.draft.silences.count - 1)
                }
            }
            note(facts.width > 0 ? .redactMovieNote : .redactSoundNote)
        }
        if !marks.isEmpty {
            Section {
                Picker(selection: $selectedMark) {
                    ForEach(marks, id: \.self) { mark in Text(verbatim: name(mark)).tag(Optional(mark)) }
                } label: { Text(verbatim: text(.mediaMark)) }
                spanFields
                if case .area(let index) = selectedMark, editor.draft.areas.indices.contains(index) {
                    AreaFields(area: editor.draft.areas[index].redaction.area, labels: areaLabels) { area in
                        editor.change(undo) { $0.areas[index].redaction.area = area }
                    }
                }
                if let mark = selectedMark {
                    Button(text(.mediaRemoveMark)) {
                        selectedMark = nil
                        editor.change(undo) { draft in
                            switch mark {
                            case .area(let index): if draft.areas.indices.contains(index) { draft.areas.remove(at: index) }
                            case .silence(let index): if draft.silences.indices.contains(index) { draft.silences.remove(at: index) }
                            }
                        }
                    }
                }
            }
        }
    }

    private var marks: [MediaMark] {
        editor.draft.areas.indices.map(MediaMark.area) + editor.draft.silences.indices.map(MediaMark.silence)
    }

    private func name(_ mark: MediaMark) -> String {
        switch mark {
        case .area(let index): "\(text(.mediaArea)) \(index + 1)"
        case .silence(let index): "\(text(.mediaSilence)) \(index + 1)"
        }
    }

    // MARK: Tools without a timeline

    @ViewBuilder var loudnessControls: some View {
        Picker(selection: step(\.loudness)) {
            Text(verbatim: text(.loudnessLoud)).tag(-14.0)
            Text(verbatim: text(.loudnessSpeech)).tag(-16.0)
            Text(verbatim: text(.loudnessBroadcast)).tag(-23.0)
        } label: { Text(verbatim: text(.loudnessTarget)) }.pickerStyle(.inline)
        note(.loudnessNote)
    }

    @ViewBuilder var channelControls: some View {
        Picker(selection: step(\.channel)) {
            Text(verbatim: text(.channelMono)).tag(ChannelChange.mono)
            Text(verbatim: text(.channelLeft)).tag(ChannelChange.left)
            Text(verbatim: text(.channelRight)).tag(ChannelChange.right)
            Text(verbatim: text(.channelSwap)).tag(ChannelChange.swap)
        } label: { Text(verbatim: text(.toolChannels)) }.pickerStyle(.inline)
        note(.channelNote)
    }

    @ViewBuilder var soundPictureControls: some View {
        color(.toolBackground, \.soundPicture.background)
        color(.soundWave, \.soundPicture.wave)
        note(.soundPictureNote)
    }
}
