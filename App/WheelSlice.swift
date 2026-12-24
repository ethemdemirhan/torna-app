import AppKit
import Core
import FileSecurity
import Localization
import Observability
import Observation
import ToolPlan
import Wheel

enum WheelChoice: Equatable {
    case convert(FileFormat)
    case action(FileAction)
    case tool(Tool)
}

struct WheelSlice {
    let choice: WheelChoice
    let title: String
    let symbol: String

    init(choice: WheelChoice, title: String, symbol: String) {
        self.choice = choice
        self.title = title
        self.symbol = symbol
    }

    init(_ format: FileFormat) {
        choice = .convert(format)
        title = format.title
        symbol = format.symbol
    }

    @MainActor init(_ action: FileAction, _ text: Translator) {
        choice = .action(action)
        title = text(action.title)
        symbol = action.symbol
    }
}

extension WheelSlice {
    @MainActor init(_ tool: Tool, _ text: Translator) { self.init(choice: .tool(tool), title: text(tool.title), symbol: tool.symbol) }
}

extension Tool {
    var title: TextKey {
        switch self {
        case .compress: .toolCompress
        case .metadata: .toolMetadata
        case .edit: .toolEdit
        case .crop: .toolCrop
        case .annotate: .toolAnnotate
        case .frame: .toolFrame
        case .collage: .toolCollage
        case .redact: .toolRedact
        case .imagesToPDF: .toolImagesToPDF
        case .merge: .toolMerge
        case .split: .toolSplit
        case .organize: .toolOrganize
        case .extractArchive: .toolExtract
        case .readQR: .toolReadQR
        case .trim: .toolTrim
        case .speed: .toolSpeed
        case .join: .toolJoin
        case .snapshot: .toolSnapshot
        case .mute: .toolMute
        case .normalize: .toolNormalize
        case .channels: .toolChannels
        case .audioToVideo: .toolAudioToVideo
        }
    }

    var symbol: String {
        switch self {
        case .compress: "arrow.down.right.and.arrow.up.left"
        case .metadata: "info.circle"
        case .edit: "slider.horizontal.3"
        case .crop: "crop"
        case .annotate: "pencil.tip.crop.circle"
        case .frame: "photo.artframe"
        case .collage: "rectangle.3.group"
        case .redact: "eye.slash"
        case .imagesToPDF: "doc.richtext"
        case .merge: "arrow.triangle.merge"
        case .split: "scissors"
        case .organize: "square.grid.2x2"
        case .extractArchive: "archivebox"
        case .readQR: "qrcode.viewfinder"
        case .trim: "timeline.selection"
        case .speed: "gauge.with.dots.needle.67percent"
        case .join: "film.stack"
        case .snapshot: "camera"
        case .mute: "speaker.slash"
        case .normalize: "speaker.wave.2"
        case .channels: "hifispeaker.2"
        case .audioToVideo: "waveform.badge.plus"
        }
    }
}

extension FileFormat {
    /// Format names are technical, so they are uppercased without Turkish rules.
    var title: String { rawValue.uppercased() }

    var symbol: String {
        switch self {
        case .jpg, .png, .heic, .tiff, .bmp, .webp, .avif, .gif, .svg: "photo"
        case .pdf, .docx, .txt, .md, .rtf, .rtfd, .pages: "doc.text"
        case .html: "globe"
        case .epub: "book"
        case .pptx, .ppt: "rectangle.on.rectangle"
        case .mov, .mp4, .mkv, .webm, .avi: "film"
        case .wav, .m4a, .aiff, .mp3, .flac, .ogg, .opus: "waveform"
        case .zip, .tar, .gz: "doc.zipper"
        case .xlsx, .xls, .ods, .csv, .tsv: "tablecells"
        case .srt, .vtt: "captions.bubble"
        }
    }
}

extension FileAction {
    var title: TextKey {
        switch self {
        case .airDrop: .actionAirDrop
        case .shelf: .actionShelf
        case .copy: .actionCopy
        case .move: .actionMove
        case .copyPath: .actionCopyPath
        case .terminal: .actionTerminal
        }
    }

    var symbol: String {
        switch self {
        case .airDrop: "dot.radiowaves.left.and.right"
        case .shelf: "tray.full"
        case .copy: "doc.on.doc"
        case .move: "folder"
        case .copyPath: "text.quote"
        case .terminal: "terminal"
        }
    }
}

extension WheelKind {
    var title: TextKey {
        switch self {
        case .convert: .wheelTitle
        case .tools: .wheelToolsTitle
        case .actions: .wheelActionsTitle
        }
    }

    var keySetting: TextKey {
        switch self {
        case .convert: .settingsConvertKey
        case .tools: .settingsToolsKey
        case .actions: .settingsActionsKey
        }
    }

    var emptyText: TextKey {
        switch self {
        case .convert: .wheelNoOptions
        case .tools: .wheelNoTools
        case .actions: .wheelNoActions
        }
    }
}

extension WheelSize {
    var title: TextKey {
        switch self {
        case .small: .sizeSmall
        case .medium: .sizeMedium
        case .large: .sizeLarge
        }
    }
}

extension AppAppearance {
    var title: TextKey {
        switch self {
        case .system: .appearanceSystem
        case .light: .appearanceLight
        case .dark: .appearanceDark
        }
    }
}

extension WheelKey {
    var title: TextKey {
        switch self {
        case .shift: .keyShift
        case .control: .keyControl
        case .option: .keyOption
        case .command: .keyCommand
        }
    }
}

/// The user's wheel settings, and the slices that work for a selection.
@MainActor
@Observable
final class WheelModel {
    var keys: WheelKeys { didSet { preferences.keys = keys } }
    var size: WheelSize { didSet { preferences.size = size } }
    private(set) var hiddenFormats: Set<FileFormat>
    private(set) var hiddenActions: Set<FileAction>
    private(set) var hiddenTools: Set<Tool>
    @ObservationIgnored private let preferences: WheelPreferences
    @ObservationIgnored private let limits: Limits

    init(preferences: WheelPreferences, limits: Limits) {
        self.preferences = preferences
        self.limits = limits
        keys = preferences.keys
        size = preferences.size
        hiddenFormats = preferences.hiddenFormats
        hiddenActions = preferences.hiddenActions
        hiddenTools = preferences.hiddenTools
    }

    func show(_ isShown: Bool, _ format: FileFormat) {
        if isShown { hiddenFormats.remove(format) } else { hiddenFormats.insert(format) }
        preferences.hiddenFormats = hiddenFormats
    }

    func show(_ isShown: Bool, _ action: FileAction) {
        if isShown { hiddenActions.remove(action) } else { hiddenActions.insert(action) }
        preferences.hiddenActions = hiddenActions
    }

    func show(_ isShown: Bool, _ tool: Tool) {
        if isShown { hiddenTools.remove(tool) } else { hiddenTools.insert(tool) }
        preferences.hiddenTools = hiddenTools
    }

    var pressedKind: WheelKind? {
        let flags = NSEvent.modifierFlags
        let all: [(NSEvent.ModifierFlags, WheelKey)] = [
            (.shift, .shift), (.control, .control), (.option, .option), (.command, .command)]
        return keys.kind(pressed: Set(all.filter { flags.contains($0.0) }.map(\.1)))
    }

    /// `limit` bounds the search inside folders.
    func slices(_ kind: WheelKind, for files: [URL], within limit: Duration, _ text: Translator) -> [WheelSlice] {
        switch kind {
        case .convert:
            // A selection that cannot be searched has no conversions.
            do { return slices(try FileSelection(files, deadline: .now + limit).outputs) } catch { return [] }
        case .tools:
            return ToolCatalog.tools(for: files.map { FileFormat(fileExtension: $0.pathExtension) })
                .filter { !hiddenTools.contains($0) }.map { WheelSlice($0, text) }
        case .actions:
            guard (1...limits.filesPerOperation).contains(files.count) else { return [] }
            return FileAction.allCases.filter { !hiddenActions.contains($0) && works($0, files) }.map { WheelSlice($0, text) }
        }
    }

    func slices(_ formats: [FileFormat]) -> [WheelSlice] {
        formats.filter { !hiddenFormats.contains($0) }.map { WheelSlice($0) }
    }

    private func works(_ action: FileAction, _ files: [URL]) -> Bool {
        switch action {
        case .shelf, .copy, .move, .copyPath: return true
        case .airDrop: return NSSharingService(named: .sendViaAirDrop)?.canPerform(withItems: files) == true
        case .terminal:
            // More folders than Terminal should open at once.
            do { return try !FileActions.terminalFolders(for: files, limits: limits).isEmpty } catch { return false }
        }
    }
}
