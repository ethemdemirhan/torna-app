import AppKit
import FileSecurity
import Observability

public enum ClipboardContent: Equatable, Sendable {
    case files([URL])
    /// An image or text that has no file yet.
    case data(Data, FileFormat)
}

/// Called only when the user pastes. Nothing here watches the clipboard or keeps its content.
public enum ClipboardReader {
    /// Set by password managers. Defined at nspasteboard.org.
    private static let confidential: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]

    public static func read(_ pasteboard: NSPasteboard, limits: Limits = Limits()) throws -> ClipboardContent {
        // Only the type names are read before this check, never the content.
        let types = (pasteboard.types ?? []) + (pasteboard.pasteboardItems ?? []).flatMap(\.types)
        guard !types.contains(where: { confidential.contains($0.rawValue) }) else { throw CodedError(.pasteConcealed) }

        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty { return .files(files) }
        for (type, format) in [(NSPasteboard.PasteboardType.png, FileFormat.png), (.tiff, .tiff)] {
            guard let data = pasteboard.data(forType: type), !data.isEmpty else { continue }
            guard Int64(data.count) <= limits.imageBytes else { throw CodedError(.inputTooLarge) }
            return .data(data, format)
        }
        guard let text = pasteboard.string(forType: .string), !text.allSatisfy(\.isWhitespace)
        else { throw CodedError(.pasteEmpty) }
        let data = Data(text.utf8)
        guard Int64(data.count) <= limits.textBytes else { throw CodedError(.inputTooLarge) }
        return .data(data, .txt)
    }

    /// What the wheel offers. Clipboard content has no file, so its own format is a useful choice too.
    public static func outputs(for format: FileFormat) -> [FileFormat] {
        // macOS hands over many images as TIFF only. PNG is what users expect for those.
        format == .tiff ? FormatCatalog.outputs(for: format) : [format] + FormatCatalog.outputs(for: format)
    }
}
