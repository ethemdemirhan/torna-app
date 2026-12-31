#if DEBUG
import AppKit
import AVFoundation
import Core
import CoreImage
import FileSecurity
import ImageIO
import Localization
import Observability
import ServiceBridge
import ToolPlan
import UniformTypeIdentifiers

/// Debug builds only: `--self-check` converts generated files through the real XPC service
/// and writes the resulting log lines to standard output.
enum SelfCheck {
    static let argument = "--self-check"

    struct OutputSink: LogSink {
        func write(_ record: LogRecord) -> Bool {
            do {
                var line = try record.jsonLine()
                line.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: line)
                return true
            } catch { return false }
        }
    }

    /// Uses the compiled tables of this bundle and separate defaults, never the user's settings.
    @MainActor
    private static func checkLanguages() -> Bool {
        let name = "self-check-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { return false }
        defer { defaults.removePersistentDomain(forName: name) }
        let model = LanguageModel(preference: LanguagePreference(defaults: defaults), log: EventLog(sinks: []))
        let delegate = AppDelegate(environment: AppEnvironment())
        var titles = [MainMenu.make(model.text, target: delegate).items.map(\.title)]
        model.onChange = { titles.append(MainMenu.make(model.text, target: delegate).items.map(\.title)) }
        model.selection = .turkish
        model.selection = .english
        let isComplete = AppLanguage.allCases.allSatisfy { language in
            let text = Translator(language: language, bundle: .main)
            return TextKey.allCases.allSatisfy { text($0) != $0.rawValue }
                && ErrorCode.allCases.allSatisfy { text.explanation($0) != $0.rawValue }
        }
        let english = [Brand.name, "File", "Edit", "Window"]
        return isComplete && titles == [english, [Brand.name, "Dosya", "Düzen", "Pencere"], english]
    }

    /// VoiceOver reads the focused element, so the wheel has to report the highlighted slice as focused.
    @MainActor
    private static func checkWheelAccessibility() -> Bool {
        let view = WheelView(text: Translator(language: .english, bundle: .main))
        let window = NSPanel(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = view
        window.makeFirstResponder(view)
        let focus = {
            (window.accessibilityFocusedUIElement as? NSAccessibilityElement)?.accessibilityLabel()
        }
        view.reset(.convert, slices: [FileFormat.jpg, .pdf].map { WheelSlice($0) })
        guard focus() == "Convert to JPG" else { return false }
        view.moveHighlight(by: 1)
        guard focus() == "Convert to PDF" else { return false }
        // VoiceOver's own cursor moves the highlight too, so Return chooses what was read last.
        (view.accessibilityChildren()?.first as? NSAccessibilityElement)?.setAccessibilityFocused(true)
        guard focus() == "Convert to JPG" else { return false }
        (view.accessibilityChildren()?.last as? NSAccessibilityElement)?.setAccessibilityFocused(true)
        return focus() == "Cancel"
    }

    /// macOS reports a drag only when the pointer moves, so another key has to fill the wheel without a new report.
    @MainActor
    private static func checkWheelKeyChange() -> Bool {
        let view = WheelView(text: Translator(language: .english, bundle: .main))
        let names = { (view.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() } }
        let slices: ([URL]) -> [WheelSlice] = { $0.count == 1 ? [WheelSlice(.jpg), WheelSlice(.pdf)] : [] }
        view.reset(.convert, slices: nil, find: slices)
        guard names() == ["Cancel"] else { return false }
        view.receive([URL(filePath: "/sample.png")])
        guard names() == ["Convert to JPG", "Convert to PDF", "Cancel"] else { return false }
        view.reset(.convert, slices: nil) { $0.count == 1 ? [WheelSlice(.heic)] : [] }
        guard names() == ["Convert to HEIC", "Cancel"] else { return false }
        // The next drag may carry other files.
        view.forgetFiles()
        view.reset(.convert, slices: nil, find: slices)
        guard names() == ["Cancel"] else { return false }
        // The wheel of a new drag is filled before macOS reports the drag to it.
        view.carry([URL(filePath: "/sample.png")])
        view.reset(.convert, slices: nil, find: slices)
        return names() == ["Convert to JPG", "Convert to PDF", "Cancel"]
    }

    /// After a drop another app stays active, so only a higher level keeps the question above the list and the shelf.
    @MainActor
    private static func checkFolderPanelLevel() -> Bool {
        FolderAuthorizer.makePanel().level > .floating
    }

    /// Only the Dock's own Quit keeps the app in the menu bar. macOS lets nobody write the sender of an event,
    /// so the sender is checked apart from the event.
    @MainActor
    private static func checkDockQuit() -> Bool {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return false }
        let unsigned = NSAppleEventDescriptor(
            eventClass: kCoreEventClass, eventID: kAEQuitApplication, targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        return AppDelegate.isDock(dock.processIdentifier) && !AppDelegate.isDock(getpid())
            && !AppDelegate.isQuitFromDock(unsigned) && !AppDelegate.isQuitFromDock(nil)
    }

    /// Opening the log again shows the newest event first, while an export always runs from old to new.
    @MainActor
    private static func checkLogOrder() async throws -> Bool {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { do { try FileManager.default.removeItem(at: folder) } catch { assertionFailure("Log folder was left behind") } }
        // Two events share a moment, and one has no duration.
        let samples: [(second: Double, duration: Int64?)] = [(1, 100), (2, 20), (2, nil), (3, 3)]
        let records = samples.map {
            LogRecord(
                timestamp: Date(timeIntervalSince1970: $0.second), level: .info, event: .stepFinished, component: .app,
                trace: nil, fields: LogFields(durationMs: $0.duration), environment: .current())
        }
        let text = try LogReader.diagnostics(records)
        try Data(text.utf8).write(to: folder.appending(path: "events-1970-01-01.jsonl"))
        let model = LogModel(reader: LogReader(folder: folder))
        await model.open()
        guard model.entries.map(\.id) == [3, 2, 1, 0], model.openings == 1 else { return false }
        model.order = [KeyPathComparator(\.duration, comparator: EmptyLast<Int64>())]
        guard model.entries.map(\.id) == [3, 1, 0, 2] else { return false }
        // Refresh and a new search load again and keep the order.
        await model.load()
        guard model.entries.map(\.id) == [3, 1, 0, 2] else { return false }
        model.prepareExport()
        guard model.export == text else { return false }
        await model.open()
        return model.entries.map(\.id) == [3, 2, 1, 0] && model.openings == 2
    }

    /// The app may always write to its own container, so nobody has to be asked.
    struct OwnFolder: FolderAuthorizing {
        func authorize(_ folder: URL) async throws -> FolderGrant { FolderGrant() }
    }

    @MainActor
    static func run() async -> Int32 {
        guard checkLanguages() else { return 3 }
        // An unexpanded build setting would show up in the window title.
        guard !Brand.name.isEmpty, Brand.title.hasPrefix(Brand.name), Brand.title.hasSuffix(Brand.tagline),
              !Brand.title.contains("$") else { return 12 }
        guard checkWheelAccessibility() else { return 8 }
        guard checkWheelKeyChange() else { return 13 }
        guard checkFolderPanelLevel() else { return 14 }
        guard checkDockQuit() else { return 16 }
        let log = EventLog(sinks: [OutputSink()])
        let service = Brand.serviceIdentifier
        let client = ServiceClient(
            requirement: PeerRequirement.forPeer(identifier: service) ?? "never", timeout: .seconds(30), log: log
        ) { NSXPCConnection(serviceName: service) }
        let convert = ConvertFiles(service: XPCConversionService(client: client, limits: Limits()), folders: OwnFolder(), log: log)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        do {
            guard try await checkLogOrder() else { return 15 }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let png = folder.appending(path: "valid.png")
            let fake = folder.appending(path: "fake.png")
            let taken = folder.appending(path: "valid.jpg")
            let content = try makePNG()
            try content.write(to: png)
            try Data("plain text".utf8).write(to: fake)
            try Data("taken".utf8).write(to: taken)

            let start = ContinuousClock.now
            let report = await convert.run([png, fake].map { SourceFile(.init(url: $0)) }, to: .jpg)
            // Catches the delay macOS adds when the service is restarted too often.
            guard start.duration(to: .now) < .seconds(8) else { return 4 }
            guard report.jobs.map(\.result) == [.completed, .failed(.inputTypeMismatch)],
                  report.jobs[0].notices == [.transparencyFilled], let output = report.jobs[0].output else { return 1 }
            // The sandbox marks every file it writes, so the quarantine rule is exercised here too.
            let result = try FileAccess.open(output, maximumBytes: 10_000_000)
            guard output.lastPathComponent == "valid 2.jpg", result.isQuarantined,
                  try TypeValidation.detect(result.handle.read(upToCount: 64) ?? Data()) == [.jpg],
                  try Data(contentsOf: png) == content, try Data(contentsOf: taken) == Data("taken".utf8)
            else { return 5 }
            guard try await checkFormats(convert, in: folder, png: png) else { return 6 }
            guard try await checkTools(client, log, in: folder) else { return 9 }
            guard try await checkMedia(client, log, in: folder) else { return 11 }
            guard try await checkPasswords(client, log, in: folder) else { return 10 }
            guard try await checkActions(client, log, in: folder, png: png) else { return 7 }
            try FileManager.default.removeItem(at: folder)
            return 0
        } catch {
            return 2
        }
    }

    /// Previews are drawn by the real service. The move and the history run inside the real sandbox.
    @MainActor
    private static func checkActions(_ client: ServiceClient, _ log: EventLog, in folder: URL, png: URL) async throws -> Bool {
        let preview = PreviewFile(service: XPCPreviewService(client: client), log: log)
        for name in ["valid.png", "note.md", "note.docx", "book.pdf", "movie.mov", "sound.wav"] {
            guard case .success(let picture) = await preview.load(folder.appending(path: name)),
                  max(picture.width, picture.height) > 100 else { return false }
        }
        guard case .failure(CodedError(.previewUnavailable)) = await preview.load(folder.appending(path: "archive.zip"))
        else { return false }

        let target = folder.appending(path: "target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let content = try Data(contentsOf: png)
        let old = FileReference(png)
        let report = await FileActions(folders: OwnFolder(), log: log).move([png], trace: .root(), choose: { target })
        guard report.jobs.map(\.result) == [.completed], let moved = report.jobs.first?.output,
              try Data(contentsOf: moved) == content, !FileManager.default.fileExists(atPath: png.path),
              case .moved = old.locate() else { return false }

        let name = "self-check-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { return false }
        defer { defaults.removePersistentDomain(forName: name) }
        func open() -> LibraryStore { LibraryStore(folder: folder.appending(path: "library"), defaults: defaults, log: log) }
        open().add(LibraryRecord(kind: .action(.move), items: [
            .init(source: nil, output: FileReference(moved), isCompleted: true)]))
        guard case .present = open().records.first?.items.first?.output?.locate() else { return false }
        return true
    }

    /// Every tool once through the real service and inside the real sandbox.
    private static func checkTools(_ client: ServiceClient, _ log: EventLog, in folder: URL) async throws -> Bool {
        let tool = RunTool(service: XPCToolService(client: client, limits: Limits()), folders: OwnFolder(), log: log)
        func step(_ plan: ToolPlan, _ names: String...) async throws -> URL {
            let report = await tool.run(plan, on: names.map { folder.appending(path: $0) })
            guard report.jobs.map(\.result) == [.completed], let output = report.jobs.first?.output
            else { throw CodedError(.conversionFailed) }
            return output
        }
        let area = UnitRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        var edit = ImageEdit()
        edit.quarterTurns = 1
        edit.exposure = 0.3
        let mark = Annotation(shape: .text("Note", at: UnitPoint2D(x: 0.1, y: 0.1), size: 0.1), color: .black, lineWidth: 0.01)
        for plan in [
            ToolPlan.edit(edit), .crop(area), .annotate([mark]), .frame(FrameStyle(width: 0.1, cornerRadius: 0.1, color: .white)),
            .redact([Redaction(area: area)]), .writeMetadata(MetadataChange(removesAll: true)), .compress(.targetBytes(9_000)),
        ] { _ = try await step(plan, "valid.png") }
        _ = try await step(.collage(CollageStyle(columns: 2, spacing: 0.1, background: .white)), "valid.png", "valid.heic")
        _ = try await step(.imagesToPDF(.a4), "valid.png", "valid.heic")

        let merged = try await step(.merge, "book.pdf", "note.pdf")
        let preview = PreviewFile(service: XPCPreviewService(client: client), log: log)
        guard case .success(let pages) = await preview.pages(merged), pages.count > 2 else { return false }
        let first = try await step(.organize([PagePlan(number: 1, quarterTurns: 1)]), merged.lastPathComponent)
        guard case .success(let rest) = await preview.pages(first), rest.count == 1 else { return false }
        let parts = try await step(.split(.every(1)), merged.lastPathComponent)
        guard try FileManager.default.contentsOfDirectory(atPath: parts.path).count == pages.count,
              case .success(let report) = await tool.inspect(.readMetadata, merged), !report.entries.isEmpty else { return false }

        // A Word file is a ZIP archive.
        try FileManager.default.copyItem(at: folder.appending(path: "note.docx"), to: folder.appending(path: "archive.zip"))
        let tree = try await step(.extractArchive, "archive.zip")
        guard FileManager.default.fileExists(atPath: tree.appending(path: "word/document.xml").path) else { return false }

        let filter = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("self-check".utf8)])
        guard let code = filter?.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let image = CIContext().createCGImage(code.composited(over: .white), from: code.extent.insetBy(dx: -40, dy: -40)),
              let target = CGImageDestinationCreateWithURL(
                folder.appending(path: "code.png") as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target),
              case .success(let codes) = await tool.inspect(.readQR, folder.appending(path: "code.png")) else { return false }
        return codes.entries.map(\.value) == ["self-check"]
    }

    /// Every tool for movies and sounds, and the player that the app itself uses.
    @MainActor
    private static func checkMedia(_ client: ServiceClient, _ log: EventLog, in folder: URL) async throws -> Bool {
        let tools = RunTool(service: XPCToolService(client: client, limits: Limits()), folders: OwnFolder(), log: log)
        let preview = PreviewFile(service: XPCPreviewService(client: client), log: log)
        let (movie, sound) = (folder.appending(path: "clip.mov"), folder.appending(path: "tone.wav"))
        try await writeMovie(movie, seconds: 3)
        try makeWAV(seconds: 3, hertz: 440).write(to: sound)
        let size = Int64(try Data(contentsOf: movie).count)
        let span = TimeSpan(start: 0.5, end: 1.5)
        let area = TimedRedaction(Redaction(area: UnitRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)), during: span)
        let weak = TimedRedaction(Redaction(area: UnitRect(x: 0.6, y: 0.6, width: 0.3, height: 0.3), style: .blur), during: span)
        for (plan, files) in [
            (ToolPlan.trim(span), [movie]), (.trim(span), [sound]), (.crop(area.redaction.area), [movie]), (.speed(2), [movie]),
            (.join, [movie, movie]), (.splitMedia([1]), [movie]), (.snapshot(1), [movie]), (.mute, [movie]),
            (.redactMedia(MediaRedaction(areas: [area, weak], silences: [span])), [movie]), (.redactMedia(MediaRedaction(silences: [span])), [sound]),
            (.normalize(-16), [sound]), (.channels(.mono), [sound]), (.audioToVideo(SoundPicture(background: .black, wave: .white)), [sound]),
            (.compress(.quality(0.1)), [sound]), (.compress(.targetBytes(size * 2 / 3)), [movie]),
            (.writeMetadata(MetadataChange(removesAll: true)), [movie]),
        ] {
            guard await tools.run(plan, on: files).jobs.map(\.result) == [.completed] else { return false }
        }
        for file in [movie, sound] {
            let editor = ToolEditor(.trim, files: [file], preview: preview, runner: tools)
            await editor.load()
            guard let player = editor.player, editor.failure == nil, abs(player.seconds - 3) < 0.1, editor.plan == nil,
                  file == movie || editor.pictures.count == 1 else { return false }
            player.player.volume = 0
            player.range = TimeSpan(start: 1, end: 1.4)
            player.play()
            let deadline = ContinuousClock.now + .seconds(15)
            while player.isPlaying, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            // It really played, and stopped at the end of the marked part.
            guard !player.isPlaying, player.time >= 1.4, player.time < 2.5 else { return false }
        }
        return true
    }

    /// The way of a protected PDF through a tool window and through the list of results.
    @MainActor
    private static func checkPasswords(_ client: ServiceClient, _ log: EventLog, in folder: URL) async throws -> Bool {
        let file = folder.appending(path: "protected.pdf")
        try writePages(file, protected: true)
        let tools = RunTool(service: XPCToolService(client: client, limits: Limits()), folders: OwnFolder(), log: log)
        let preview = PreviewFile(service: XPCPreviewService(client: client), log: log)
        let editor = ToolEditor(.split, files: [file], preview: preview, runner: tools)
        await editor.load()
        guard editor.needsPassword, editor.plan == nil else { return false }
        await editor.unlock(with: "wrong")
        guard editor.failure == .pdfPasswordWrong else { return false }
        await editor.unlock(with: "1234")
        guard !editor.needsPassword, editor.pictures.count == 5, editor.plan != nil else { return false }

        let activity = ActivityModel(convert: ConvertFiles(
            service: XPCConversionService(client: client, limits: Limits()), folders: OwnFolder(), log: log))
        var asked: [Bool] = []
        var answers = ["wrong", "1234", "wrong", "1234"]
        activity.onPassword = { files, isWrong, retry in
            // The list is still busy here, or somebody waiting for it would miss the question.
            guard files == [file], activity.isBusy, !answers.isEmpty else { return }
            asked.append(isWrong)
            retry(answers.removeFirst())
        }
        let shelf = ShelfModel()
        shelf.add([file])
        activity.onResult = { shelf.addResult($0, of: $1) }
        activity.start([file], to: .png, trace: .root())
        while activity.isBusy { try await Task.sleep(for: .milliseconds(20)) }
        activity.startTool(.split(.every(2)), on: [file], with: tools, trace: .root())
        while activity.isBusy { try await Task.sleep(for: .milliseconds(20)) }
        // Asked, told that it was wrong, and only the successful tries are left in the list.
        return shelf.shelf.items.count == 3 && shelf.shelf.items.first?.url == file && asked == [false, true, false, true] && activity.rows.map(\.state) == [.finished(.completed), .finished(.completed)]
    }

    /// Every converter and system framework once inside the real sandbox. Unit tests cannot show that.
    private static func checkFormats(_ convert: ConvertFiles, in folder: URL, png: URL) async throws -> Bool {
        func step(_ file: URL, _ format: FileFormat) async throws -> URL {
            let report = await convert.run([SourceFile(.init(url: file))], to: format)
            guard report.jobs.first?.result == .completed, let output = report.jobs.first?.output
            else { throw CodedError(.conversionFailed) }
            return output
        }
        for format in [FileFormat.heic, .tiff, .bmp, .webp, .avif] { _ = try await step(step(png, format), .jpg) }
        let drawing = folder.appending(path: "drawing.svg")
        try Data("<svg xmlns='http://www.w3.org/2000/svg' width='40' height='20'><circle cx='9' cy='9' r='5'/></svg>".utf8).write(to: drawing)
        for format in [FileFormat.webp, .pdf] { _ = try await step(drawing, format) }

        let note = folder.appending(path: "note.md")
        try Data("# Invoice 4711\n\n- one\n- two\n".utf8).write(to: note)
        let page = try await step(step(step(note, .docx), .pdf), .png)
        // A page that exists only as a picture has to go through text recognition.
        let text = try String(contentsOf: await step(step(page, .pdf), .txt), encoding: .utf8)
        guard text.contains("4711") else { return false }

        let book = folder.appending(path: "book.txt")
        try Data(String(repeating: "All work and no play. ", count: 900).utf8).write(to: book)
        for format in [FileFormat.xlsx, .pptx, .epub] { _ = try await step(step(note, .pdf), format) }
        let pages = try await step(step(book, .pdf), .jpg)
        guard try FileManager.default.contentsOfDirectory(atPath: pages.path).count > 1 else { return false }

        for format in [FileFormat.rtf, .html, .epub] { _ = try await step(step(note, format), .docx) }

        let table = folder.appending(path: "table.csv")
        try Data("name;value\nlake;12.5\n".utf8).write(to: table)
        guard try String(contentsOf: await step(step(step(table, .xlsx), .ods), .tsv), encoding: .utf8) == "name\tvalue\nlake\t12.5\n"
        else { return false }
        _ = try await step(table, .pdf)
        let archive = folder.appending(path: "bundle.zip")
        try FileManager.default.copyItem(at: folder.appending(path: "note.docx"), to: archive)
        let packed = try await step(archive, .gz)
        guard packed.lastPathComponent == "bundle.tar.gz", try await step(step(packed, .tar), .zip).pathExtension == "zip" else { return false }
        let subtitles = folder.appending(path: "subtitles.srt")
        try Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8).write(to: subtitles)
        _ = try await step(step(subtitles, .vtt), .srt)

        let sound = folder.appending(path: "sound.wav")
        try makeWAV().write(to: sound)
        _ = try await step(step(step(sound, .m4a), .aiff), .wav)
        _ = try await step(step(step(step(step(sound, .mp3), .flac), .opus), .ogg), .m4a)
        let film = try await step(step(try await makeMovie(in: folder), .mp4), .mov)
        for format in [FileFormat.mkv, .gif] { _ = try await step(step(film, format), .mp4) }

        // `--self-check webm < movie` also tries a kind of movie that this Mac cannot make itself.
        if let kind = CommandLine.arguments.last.flatMap(FileFormat.init(rawValue:)), let data = try FileHandle.standardInput.readToEnd() {
            let given = folder.appending(path: "given.\(kind.rawValue)")
            try data.write(to: given)
            for format in [FileFormat.mp4, .gif, .m4a] { _ = try await step(given, format) }
        }
        return true
    }

    /// Silence, or one tone.
    private static func makeWAV(seconds: Int = 1, hertz: Double = 0) -> Data {
        func number(_ value: Int, _ length: Int) -> Data { Data((0..<length).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
        let rate = 88_200
        let size = rate * seconds
        var data = Data("RIFF".utf8)
        data += number(36 + size, 4)
        data += Data("WAVEfmt ".utf8)
        // Header size, PCM, channels, sample rate, bytes per second, bytes per frame, bits.
        for (value, length) in [(16, 4), (1, 2), (1, 2), (44_100, 4), (rate, 4), (2, 2), (16, 2)] { data += number(value, length) }
        data += Data("data".utf8)
        data += number(size, 4)
        guard hertz > 0 else { return data + Data(count: size) }
        for frame in 0..<size / 2 {
            // Louder in every other half second, so that the waveform shows something.
            let volume = frame / 22_050 % 2 == 0 ? 3_000.0 : 12_000
            data += number(Int(volume * sin(2 * .pi * hertz * Double(frame) / 44_100)), 2)
        }
        return data
    }

    private static func makeMovie(in folder: URL) async throws -> URL {
        let url = folder.appending(path: "movie.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96])
        writer.add(input)
        guard writer.startWriting() else { throw CodedError(.internalError) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            guard let buffer, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
            else { throw CodedError(.internalError) }
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }

    /// Coloured, with a bar that moves from left to right once and a white square, and with sound.
    private static func writeMovie(_ url: URL, seconds: Int) async throws {
        let (width, height, rate) = (640, 360, 30)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        let tone = url.deletingLastPathComponent().appending(path: "track-\(UUID().uuidString).wav")
        try makeWAV(seconds: seconds, hertz: 440).write(to: tone)
        let asset = AVURLAsset(url: tone)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw CodedError(.internalError) }
        let reader = try AVAssetReader(asset: asset)
        let samples = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
        // Without this the writer would wait for sound before it takes all of the pictures.
        input.expectsMediaDataInRealTime = true
        sound.expectsMediaDataInRealTime = true
        reader.add(samples)
        writer.add(input)
        writer.add(sound)
        guard reader.startReading(), writer.startWriting() else { throw CodedError(.internalError) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<seconds * rate {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            guard let buffer else { throw CodedError(.internalError) }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                let done = Double(frame) / Double(seconds * rate)
                for (color, area) in [
                    (CGColor(red: 0.2 + done * 0.6, green: 0.4, blue: 0.8 - done * 0.6, alpha: 1), CGRect(x: 0, y: 0, width: width, height: height)),
                    (CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1), CGRect(x: done * Double(width - 40), y: 40, width: 40, height: 100)),
                    (CGColor(red: 1, green: 1, blue: 1, alpha: 1), CGRect(x: 80, y: 220, width: 160, height: 90)),
                ] {
                    context.setFillColor(color)
                    context.fill(area)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(rate)))
            else { throw CodedError(.internalError) }
        }
        input.markAsFinished()
        while let sample = samples.copyNextSampleBuffer() {
            while !sound.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            guard sound.append(sample) else { throw CodedError(.internalError) }
        }
        sound.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw CodedError(.internalError) }
        try FileManager.default.removeItem(at: tone)
    }

    private static func makePNG() throws -> Data {
        let data = NSMutableData()
        guard let context = CGContext(
            data: nil, width: 1_200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CodedError(.internalError) }
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1))
        context.fillEllipse(in: CGRect(x: 200, y: 100, width: 800, height: 600))
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else { throw CodedError(.internalError) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CodedError(.internalError) }
        return data as Data
    }

    /// `--show-tool <tool>...` starts the app with generated files in its own container and opens these tools.
    /// A format such as `mov` or `wav` chooses the kind of file for tools that take several.
    /// The system's file chooser cannot be operated by tests, so this skips it and the folder question.
    @MainActor
    static func showTool(_ name: String?, _ delegate: AppDelegate) async {
        guard let tool = name.flatMap(Tool.init(rawValue:)) else { return }
        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "show-tool-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let inputs = ToolCatalog.inputs(for: tool)
            let wanted = CommandLine.arguments.compactMap(FileFormat.init(rawValue:)).first(where: inputs.contains)
            guard let kind = wanted ?? [FileFormat.jpg, .pdf, .mov, .wav].first(where: inputs.contains) else { return }
            let count = ToolCatalog.counts(for: tool).lowerBound == 1 ? 1 : 3
            var files: [URL] = []
            for number in 1...count {
                let file = folder.appending(path: "sample \(number).\(kind.rawValue)")
                switch kind {
                case .pdf: try writePages(file, protected: CommandLine.arguments.contains("protected"))
                case .mov: try await writeMovie(file, seconds: 8)
                case .wav: try makeWAV(seconds: 8, hertz: 440).write(to: file)
                default: try writePhoto(file)
                }
                files.append(file)
            }
            delegate.showTool(tool, files, .root())
        } catch { exit(2) }
    }

    private static func writePages(_ file: URL, protected: Bool) throws {
        var box = CGRect(x: 0, y: 0, width: 420, height: 595)
        let code = "1234"
        let options = protected ? [kCGPDFContextUserPassword: code, kCGPDFContextOwnerPassword: code + "5"] as CFDictionary : nil
        guard let context = CGContext(file as CFURL, mediaBox: &box, options) else { throw CodedError(.internalError) }
        for page in 1...5 {
            context.beginPage(mediaBox: &box)
            context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1))
            // Page N shows N bars, at the bottom, so that order and rotation can be seen.
            for bar in 0..<page { context.fill(CGRect(x: 40 + bar * 60, y: 40, width: 40, height: 300)) }
            context.endPage()
        }
        context.closePDF()
    }

    private static func writePhoto(_ file: URL) throws {
        guard let context = CGContext(
            data: nil, width: 1_600, height: 1_000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CodedError(.internalError) }
        for (color, area) in [
            (CGColor(red: 0.5, green: 0.75, blue: 0.95, alpha: 1), CGRect(x: 0, y: 400, width: 1_600, height: 600)),
            (CGColor(red: 0.3, green: 0.6, blue: 0.3, alpha: 1), CGRect(x: 0, y: 0, width: 1_600, height: 400)),
            (CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1), CGRect(x: 1_200, y: 700, width: 200, height: 200)),
            (CGColor(red: 1, green: 1, blue: 1, alpha: 1), CGRect(x: 200, y: 120, width: 600, height: 160)),
        ] {
            context.setFillColor(color)
            context.fill(area)
        }
        guard let image = context.makeImage() else { throw CodedError(.internalError) }
        CGImageDestinationAddImage(target, image, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 41.0, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Sample"]] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw CodedError(.internalError) }
    }

    /// `--render-wheel [en] [tools|format...]` writes a picture of the wheel to standard output, to review its look.
    @MainActor
    static func renderWheel(_ arguments: [String]) -> Int32 {
        let view = WheelView(text: Translator(language: arguments.contains("en") ? .english : .turkish, bundle: .main))
        let options = arguments.compactMap(FileFormat.init(rawValue:))
        if arguments.contains("tools") {
            view.reset(.tools, slices: ToolCatalog.tools(for: [options.first ?? .png]).map { WheelSlice($0, view.text) })
            return write(view)
        }
        view.reset(
            options.isEmpty ? .actions : .convert,
            slices: options.isEmpty ? FileAction.allCases.map { WheelSlice($0, view.text) } : options.map { WheelSlice($0) })
        return write(view)
    }

    @MainActor
    private static func write(_ view: NSView) -> Int32 {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 1 }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return 1 }
        do { try FileHandle.standardOutput.write(contentsOf: data) } catch { return 2 }
        return 0
    }
}
#endif
