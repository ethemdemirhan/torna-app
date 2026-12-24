import Foundation
import Observability

/// Names and sizes of extracted files. The service sends it in front of the file contents.
public struct ArchiveManifest: Sendable, Codable, Equatable {
    public struct File: Sendable, Codable, Equatable {
        /// Relative, separated by "/".
        public let path: String
        public let byteCount: Int64

        public init(path: String, byteCount: Int64) {
            self.path = path
            self.byteCount = byteCount
        }

        var components: [String] { path.split(separator: "/", omittingEmptySubsequences: false).map(String.init) }
    }

    static let maximumBytes = 20_000_000
    /// A GZ file does not have to say what its content is called. The app then uses the name of the archive.
    public static let unnamed = "file"
    private static let maximumDepth = 50
    public let files: [File]

    /// Throws when a name could reach outside the new folder, or when two names meet on a disk
    /// that ignores case and accents.
    public init(files: [File], limits: Limits) throws {
        self.files = files
        try check(limits)
    }

    /// The app checks everything again, because the service is not trusted.
    init(reading data: Data, limits: Limits) throws {
        guard data.count <= Self.maximumBytes else { throw CodedError(.serviceProtocolError) }
        do { self = try JSONDecoder().decode(Self.self, from: data) } catch { throw CodedError(.serviceProtocolError) }
        try check(limits)
    }

    private func check(_ limits: Limits) throws {
        guard !files.isEmpty else { throw CodedError(.inputEmpty) }
        guard files.count <= limits.archiveEntries else { throw CodedError(.inputTooLarge) }
        var names: Set<String> = []
        var folders: Set<String> = []
        for file in files {
            let parts = file.components
            guard file.byteCount >= 0, parts.count <= Self.maximumDepth, parts.allSatisfy(Self.isSafe)
            else { throw CodedError(.inputArchiveUnsafe) }
            let folded = parts.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
            guard names.insert(folded.joined(separator: "/")).inserted else { throw CodedError(.inputArchiveUnsafe) }
            for end in folded.indices.dropFirst() { folders.insert(folded[..<end].joined(separator: "/")) }
        }
        guard names.isDisjoint(with: folders) else { throw CodedError(.inputArchiveUnsafe) }
        var total: Int64 = 0
        for file in files {
            let (sum, overflow) = total.addingReportingOverflow(file.byteCount)
            guard !overflow, sum <= limits.extractedBytes else { throw CodedError(.inputTooLarge) }
            total = sum
        }
    }

    public static func isUsable(_ name: String) -> Bool { isSafe(name) && !name.hasPrefix(".") }

    private static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255
            && !name.contains { $0 == "/" || $0 == ":" || $0 == "\\" }
            // The same rule that names of converted files follow: nothing invisible, nothing that turns the text around.
            && OutputName.isVisible(name)
    }
}
