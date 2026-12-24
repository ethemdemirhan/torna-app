import Foundation
import Observability

/// Builds "name.ext", "name 2.ext", ... from an untrusted source name.
public struct OutputName: Sendable {
    private static let maximumBytes = 255
    private let base: String
    private let format: FileFormat

    public init(sourceName: String, format: FileFormat) {
        self.format = format
        var text = String.UnicodeScalarView()
        // "a.tar.gz" has two endings.
        let isDouble = sourceName.lowercased().hasSuffix(".tar.gz")
        let start = isDouble ? String(sourceName.dropLast(7)) : (sourceName as NSString).deletingPathExtension
        for scalar in start.unicodeScalars {
            if Self.isHidden(scalar) { continue }
            text.append(scalar == "/" || scalar == ":" ? "-" : scalar)
        }
        // A leading dot would create a hidden file.
        let trimmed = String(text).trimmingCharacters(in: .whitespaces)
            .drop { $0 == "." }.trimmingCharacters(in: .whitespaces)
        base = trimmed.isEmpty ? "file" : trimmed
    }

    /// Bidirectional and invisible characters can disguise the real extension.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        let hidden: Set<UInt32> = [0x061C, 0x200B, 0x200E, 0x200F, 0x2028, 0x2029, 0x2060, 0xFEFF]
        return scalar.properties.generalCategory == .control || hidden.contains(scalar.value)
            || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    static func isVisible(_ name: String) -> Bool { !name.unicodeScalars.contains(where: isHidden) }

    public func candidate(_ number: Int) -> String {
        fitted((number > 1 ? " \(number)" : "") + ".\(format.fileExtension)")
    }

    /// Name of the folder that holds the parts of one source.
    public func folderCandidate(_ number: Int) -> String { fitted(number > 1 ? " \(number)" : "") }

    /// "name 01.ext", with leading zeros so that every file browser sorts pages correctly.
    public func part(_ number: Int, of count: Int) -> String {
        let digits = String(number)
        let zeros = String(repeating: "0", count: max(0, String(count).count - digits.count))
        return fitted(" \(zeros)\(digits).\(format.fileExtension)")
    }

    private func fitted(_ suffix: String) -> String {
        var name = base
        while name.utf8.count + suffix.utf8.count > Self.maximumBytes { name.removeLast() }
        return name + suffix
    }
}
