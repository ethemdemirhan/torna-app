import Foundation
import Observability

/// Identifies a file from its first bytes. An empty result means "not recognised".
public enum TypeValidation {
    static let headLength = 4_096
    /// The part of an archive that makes it a document of this kind.
    private static let parts: [FileFormat: String] = [.docx: "word/document.xml", .xlsx: "xl/workbook.xml", .ods: "content.xml",
        .pptx: "ppt/presentation.xml", .epub: "META-INF/container.xml"]
    /// Other archives name their kind in a file of its own.
    private static let kinds: [FileFormat: String] = [.ods: "application/vnd.oasis.opendocument.spreadsheet", .epub: "application/epub+zip"]

    public static func validate(_ handle: FileHandle, declared: FileFormat, limits: Limits = Limits()) throws {
        let head = try FileAccess.read(handle, at: 0, count: headLength)
        if let part = parts[declared] {
            // Office puts a document with a password into another container.
            if head.starts(with: CompoundFile.signature), try CompoundFile(handle, limits: limits).contains("EncryptedPackage") {
                throw CodedError(.inputProtected)
            }
            guard head.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]) else { throw CodedError(.inputTypeMismatch) }
            let archive = try ZipArchive(handle, limits: limits)
            guard archive.contains(part) else { throw CodedError(.inputTypeMismatch) }
            if let kind = kinds[declared] {
                guard let named = try archive.read("mimetype"), named.starts(with: Data(kind.utf8)) else { throw CodedError(.inputTypeMismatch) }
            } else { guard archive.contains("[Content_Types].xml") else { throw CodedError(.inputTypeMismatch) } }
            return
        }
        if declared == .pages {
            guard head.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]) else { throw CodedError(.inputTypeMismatch) }
            let archive = try ZipArchive(handle, limits: limits)
            guard ["Index/Document.iwa", "Index.zip", "index.xml", "index.xml.gz"].contains(where: archive.contains)
            else { throw CodedError(.inputTypeMismatch) }
            return
        }
        if declared == .rtf || declared == .rtfd {
            guard head.starts(with: Data("{\\rtf".utf8)) else { throw CodedError(.inputTypeMismatch) }
            return
        }
        if declared == .html {
            // Old pages use other encodings than UTF-8. Their reader looks for the name of the encoding.
            let isWide = head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF])
            guard isWide || !hasControl(head) else { throw CodedError(.inputTypeMismatch) }
            return
        }
        if declared == .xls || declared == .ppt {
            // The reader looks for the content inside.
            guard head.starts(with: CompoundFile.signature) else { throw CodedError(.inputTypeMismatch) }
            return
        }
        if declared == .tar {
            guard TarFile.isHeader(head) else { throw CodedError(.inputTypeMismatch) }
            return
        }
        if declared == .gz {
            guard head.starts(with: GzipFile.signature) else { throw CodedError(.inputTypeMismatch) }
            return
        }
        if declared == .zip {
            // An empty archive starts with its end record.
            guard [[0x50, 0x4B, 0x03, 0x04], [0x50, 0x4B, 0x05, 0x06]].contains([UInt8](head.prefix(4)))
            else { throw CodedError(.inputTypeMismatch) }
            return
        }
        let isDeclaredText = [.txt, .md, .svg, .csv, .tsv, .srt, .vtt].contains(declared)
        if isDeclaredText, detect(head).isEmpty, !hasControl(head) { throw CodedError(.inputEncodingUnsupported) }
        // Formats written as text have no first bytes of their own. Their readers check the content.
        guard detect(head).contains(isDeclaredText ? .txt : declared) else { throw CodedError(.inputTypeMismatch) }
    }

    public static func isTar(_ handle: FileHandle) throws -> Bool { TarFile.isHeader(try FileAccess.read(handle, at: 0, count: TarFile.block)) }

    public static func detect(_ head: Data) -> Set<FileFormat> {
        let bytes = [UInt8](head.prefix(headLength))
        func has(_ expected: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + expected.count
                && bytes[offset..<(offset + expected.count)].elementsEqual(expected)
        }
        func has(_ expected: String, at offset: Int = 0) -> Bool { has(Array(expected.utf8), at: offset) }

        if has([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return [.png] }
        if has([0xFF, 0xD8, 0xFF]) { return [.jpg] }
        if has([0x49, 0x49, 0x2A, 0x00]) || has([0x4D, 0x4D, 0x00, 0x2A]) { return [.tiff] }
        if has("BM"), bytes.count >= 26, bytes[6..<10].allSatisfy({ $0 == 0 }) { return [.bmp] }
        if has("%PDF-") { return [.pdf] }
        if has("RIFF"), has("WAVE", at: 8) { return [.wav] }
        if has("RIFF"), has("WEBP", at: 8) { return [.webp] }
        if has("RIFF"), has("AVI ", at: 8) { return [.avi] }
        // WEBM is a kind of MKV and names itself within its first bytes.
        if has([0x1A, 0x45, 0xDF, 0xA3]) {
            let start = String(decoding: bytes.prefix(80), as: UTF8.self)
            return start.contains("webm") ? [.webm, .mkv] : start.contains("matroska") ? [.mkv] : []
        }
        if has("GIF87a") || has("GIF89a") { return [.gif] }
        if has("FORM"), has("AIFF", at: 8) || has("AIFC", at: 8) { return [.aiff] }
        if has("fLaC") { return [.flac] }
        // The first page of an Ogg file holds only the header of its codec.
        if has("OggS") { return has("OpusHead", at: 28) ? [.ogg, .opus] : has([1] + Array("vorbis".utf8), at: 28) ? [.ogg] : [] }
        if has("ID3"), bytes.count >= 10, (2...4).contains(bytes[3]) { return [.mp3] }
        if isMP3Frame(bytes) { return [.mp3] }
        if has("ftyp", at: 4), bytes.count >= 12 {
            return brand(String(decoding: bytes[8..<12], as: UTF8.self))
        }
        // QuickTime files written before the ftyp box existed.
        if ["moov", "mdat", "wide", "free", "skip"].contains(where: { has($0, at: 4) }) { return [.mov] }
        return isText(bytes, truncated: bytes.count == headLength) ? [.txt, .md] : []
    }

    private static func brand(_ brand: String) -> Set<FileFormat> {
        switch brand {
        case "qt  ": [.mov]
        case "heic", "heix", "hevc", "hevx", "msf1": [.heic]
        case "avif", "avis": [.avif]
        // Allowed for both. The converter finds out which one it is.
        case "mif1": [.heic, .avif]
        case "M4A ", "M4B ": [.m4a]
        // Generic brands are used for both. The converter later checks for a video track.
        case "isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ", "dash": [.mp4, .m4a]
        default: []
        }
    }

    /// The start of a frame, "layer 3", and no reserved bit rate or sample rate.
    private static func isMP3Frame(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 4 && bytes[0] == 0xFF && bytes[1] & 0xE6 == 0xE2 && bytes[1] & 0x18 != 0x08
            && bytes[2] & 0xF0 != 0xF0 && bytes[2] & 0xF0 != 0 && bytes[2] & 0x0C != 0x0C
    }

    private static func hasControl(_ bytes: some Sequence<UInt8>) -> Bool {
        bytes.contains { $0 < 0x20 && ![0x09, 0x0A, 0x0C, 0x0D].contains($0) || $0 == 0x7F }
    }

    private static func isText(_ bytes: [UInt8], truncated: Bool) -> Bool {
        guard !bytes.isEmpty else { return false }
        // UTF-16 is accepted only with its byte order mark.
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) { return bytes.count > 2 }
        guard !hasControl(bytes) else { return false }
        // The window may cut a multi-byte character, so allow up to three trailing bytes to be missing.
        return (0...(truncated ? 3 : 0)).contains { String(bytes: bytes.dropLast($0), encoding: .utf8) != nil }
    }
}
