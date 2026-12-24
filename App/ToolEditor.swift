import Core
import CoreGraphics
import FileSecurity
import Foundation
import Observability
import Observation
import ToolPlan

/// Everything a user can change in a tool window. One value, so that undo simply puts an old one back.
struct ToolDraft: Equatable {
    struct Page: Equatable, Identifiable {
        let id = UUID()
        var plan: PagePlan
    }

    var files: [URL]
    var edit = ImageEdit()
    var crop = UnitRect.full
    var marks: [Annotation] = []
    var frame = FrameStyle(width: 0.05, cornerRadius: 0, color: .white)
    var collage = CollageStyle(columns: 2, spacing: 0.04, background: .white)
    var redactions: [Redaction] = []
    var paper = PagePaper.fitImage
    var pages: [Page] = []
    var splitsByRange = false
    var every = 1
    var ranges = ""
    var usesTarget = false
    var quality = 0.6
    var targetKilobytes = 500
    var removesAll = false
    var removesLocation = false
    var fields: [MetadataField: String] = [:]
    /// The part that Trim keeps.
    var span = TimeSpan(start: 0, end: 0)
    var speed = 1.0
    var cuts: [Double] = []
    var areas: [TimedRedaction] = []
    var silences: [TimeSpan] = []
    var loudness = -16.0
    var channel = ChannelChange.mono
    var soundPicture = SoundPicture(
        background: PlanColor(red: 0.08, green: 0.09, blue: 0.12), wave: PlanColor(red: 0.35, green: 0.7, blue: 1))
}

@MainActor
@Observable
final class ToolEditor {
    let tool: Tool
    var draft: ToolDraft
    /// Upright and small. Empty for tools that show no picture.
    private(set) var pictures: [CGImage] = []
    /// The order in which `pictures` were loaded.
    let loadedFiles: [URL]
    private(set) var report: ToolReport?
    private(set) var media: MediaFacts?
    /// Only for tools with a timeline.
    private(set) var player: MediaPlayer?
    private(set) var failure: ErrorCode?
    private(set) var isLoading = true
    /// Lives as long as the window. Never saved or logged.
    private(set) var password: String?
    let format: FileFormat?
    @ObservationIgnored private let preview: PreviewFile
    @ObservationIgnored private let runner: RunTool
    @ObservationIgnored private var before: ToolDraft?

    init(_ tool: Tool, files: [URL], preview: PreviewFile, runner: RunTool) {
        self.tool = tool
        self.preview = preview
        self.runner = runner
        format = files.first.flatMap { FileFormat(fileExtension: $0.pathExtension) }
        draft = ToolDraft(files: files)
        loadedFiles = files
        if tool == .collage { draft.collage.columns = max(1, Int(Double(files.count).squareRoot().rounded(.up))) }
    }

    var needsPassword: Bool { failure == .pdfPasswordRequired || failure == .pdfPasswordWrong }
    var isMedia: Bool { format.map(ToolCatalog.media.contains) ?? false }
    /// Tools that work on one moment or part of a recording. Speed can be tried out when there is only one file.
    var hasTimeline: Bool {
        isMedia && draft.files.count == 1 && [.trim, .crop, .redact, .split, .snapshot, .speed].contains(tool)
    }
    var isShowingOnly: Bool { tool == .readQR }

    func unlock(with password: String) async {
        self.password = password
        await load()
    }

    func load() async {
        guard let first = draft.files.first else { return }
        (isLoading, failure, pictures) = (true, nil, [])
        defer { isLoading = false }
        if hasTimeline { return await loadMedia(first) }
        switch tool {
        case .edit, .crop, .annotate, .frame, .redact:
            accept(await preview.load(first)) { pictures = [$0.image].compactMap(\.self) }
        case .collage:
            for file in draft.files {
                guard !Task.isCancelled, failure == nil else { return }
                accept(await preview.load(file)) { if let image = $0.image { pictures.append(image) } }
            }
        case .split, .organize:
            accept(await preview.pages(first, password: password)) {
                pictures = $0.compactMap(\.image)
                draft.pages = pictures.indices.map { .init(plan: PagePlan(number: $0 + 1)) }
            }
        case .metadata, .readQR:
            accept(await runner.inspect(tool == .readQR ? .readQR : .readMetadata, first, password: password)) {
                report = $0
                draft.fields = $0.fields
            }
        case .compress, .imagesToPDF, .merge, .extractArchive, .trim, .speed, .join, .snapshot, .mute, .normalize, .channels, .audioToVideo:
            break
        }
    }

    /// Nothing is played before the service has read the file without objections.
    private func loadMedia(_ file: URL) async {
        accept(await runner.inspect(.inspectMedia(tool), file)) { media = $0.media }
        guard failure == nil, let media else {
            failure = failure ?? .serviceProtocolError
            return
        }
        draft.span = TimeSpan(start: 0, end: media.seconds)
        // Long recordings have no waveform, which is no reason to refuse them.
        if media.width == 0, case .success(let picture) = await preview.load(file) { pictures = [picture.image].compactMap(\.self) }
        guard !Task.isCancelled else { return }
        player = MediaPlayer(file, seconds: media.seconds)
    }

    private func accept<Value>(_ result: Result<Value, CodedError>, _ body: (Value) -> Void) {
        switch result {
        case .success(let value): body(value)
        case .failure(let error): failure = error.code
        }
    }

    // MARK: Undo

    /// One undo step per call.
    func change(_ undo: UndoManager?, _ body: (inout ToolDraft) -> Void) {
        begin()
        body(&draft)
        end(undo)
    }

    /// Everything between `begin` and `end` is one step, such as moving a slider.
    func begin() { before = before ?? draft }

    func end(_ undo: UndoManager?) {
        defer { before = nil }
        guard let before, before != draft else { return }
        register(before, undo)
    }

    private func register(_ old: ToolDraft, _ undo: UndoManager?) {
        undo?.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated {
                let current = editor.draft
                editor.draft = old
                // Registering while undoing is what makes redo work.
                editor.register(current, undo)
            }
        }
    }

    // MARK: Plan

    /// Nil while there is nothing sensible to save.
    var plan: ToolPlan? {
        guard !isLoading, failure == nil, let plan = candidate else { return nil }
        do { try plan.validate() } catch { return nil }
        return plan
    }

    private var candidate: ToolPlan? {
        switch tool {
        case .compress:
            // The size of pictures inside a PDF is chosen by the system.
            .compress(draft.usesTarget ? .targetBytes(Int64(draft.targetKilobytes) * 1_000) : .quality(draft.quality))
        case .metadata: metadataPlan
        case .edit: draft.edit == ImageEdit() ? nil : .edit(draft.edit)
        case .crop: draft.crop == .full ? nil : .crop(draft.crop)
        case .annotate: .annotate(draft.marks)
        case .frame: .frame(draft.frame)
        case .collage: .collage(draft.collage)
        case .redact: isMedia ? .redactMedia(MediaRedaction(areas: draft.areas, silences: draft.silences)) : .redact(draft.redactions)
        case .imagesToPDF: .imagesToPDF(draft.paper)
        case .merge: .merge
        case .split where isMedia: .splitMedia(draft.cuts)
        case .split:
            draft.splitsByRange ? PDFSplit.ranges(draft.ranges, pageCount: pictures.count).map { .split($0) }
                : .split(.every(draft.every))
        case .organize: draft.pages.map(\.plan) == pictures.indices.map { PagePlan(number: $0 + 1) } ? nil : .organize(draft.pages.map(\.plan))
        case .extractArchive: .extractArchive
        case .readQR: nil
        case .trim: draft.span == TimeSpan(start: 0, end: media?.seconds ?? 0) ? nil : .trim(draft.span)
        case .speed: draft.speed == 1 ? nil : .speed(draft.speed)
        case .join: .join
        case .snapshot: .snapshot(player?.time ?? 0)
        case .mute: .mute
        case .normalize: .normalize(draft.loudness)
        case .channels: .channels(draft.channel)
        case .audioToVideo: .audioToVideo(draft.soundPicture)
        }
    }

    private var metadataPlan: ToolPlan? {
        let old = draft.removesAll ? [:] : report?.fields ?? [:]
        let values = draft.fields.filter { !(draft.removesAll && $0.value.isEmpty) && $0.value != old[$0.key] ?? "" }
        guard draft.removesAll || draft.removesLocation || !values.isEmpty else { return nil }
        return .writeMetadata(MetadataChange(removesAll: draft.removesAll, removesLocation: draft.removesLocation, values: values))
    }

    /// Drawn by the same code that makes the result.
    @concurrent
    nonisolated static func render(_ plan: ToolPlan, _ pictures: [CGImage]) async -> CGImage? {
        do {
            if case .collage(let style) = plan {
                return try PlanRenderer.collage(style, count: pictures.count, cellSide: 300) { index, _ in pictures[index] }
            }
            guard let picture = pictures.first else { return nil }
            return try PlanRenderer.apply(plan, to: picture)
        } catch { return nil } // The service reports the reason when the user saves.
    }
}
