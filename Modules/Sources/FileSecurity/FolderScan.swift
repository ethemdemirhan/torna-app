import Foundation
import Observability

/// The files behind a drop or paste. Folders are searched, links inside them are never followed.
public struct FileSelection: Sendable {
    public struct Item: Sendable, Equatable {
        public let url: URL
        /// The dropped folder that contained the file, or nil for a file that was selected itself.
        public let root: URL?
        public var format: FileFormat? { FileFormat(fileExtension: url.pathExtension) }

        public init(url: URL, root: URL? = nil) {
            self.url = url
            self.root = root
        }
    }

    public private(set) var items: [Item] = []
    /// Links, hidden files, packages and unknown types inside folders.
    public private(set) var skipped = 0

    /// `deadline` keeps the wheel responsive while a drag is over it. The result is then incomplete.
    public init(_ urls: [URL], limits: Limits = Limits(), deadline: ContinuousClock.Instant? = nil) throws {
        var visited = 0
        for url in urls {
            guard Self.isSearchable(url) else {
                items.append(Item(url: url))
                continue
            }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isPackageKey]
            guard let contents = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: Array(keys), options: [.skipsPackageDescendants]
            ) else { throw CodedError(.inputOpenFailed) }
            var found: [Item] = []
            for case let entry as URL in contents {
                try Task.checkCancellation()
                visited += 1
                if let deadline, ContinuousClock.now >= deadline { break }
                guard visited <= limits.folderEntries else { throw CodedError(.inputTooManyFiles) }
                let values: URLResourceValues
                do { values = try entry.resourceValues(forKeys: keys) } catch {
                    skipped += 1
                    continue
                }
                let isHidden = entry.lastPathComponent.hasPrefix(".")
                if values.isDirectory == true, values.isPackage != true, !isHidden { continue }
                if isHidden, values.isDirectory == true { contents.skipDescendants() }
                let item = Item(url: entry, root: url)
                let isFile = values.isRegularFile == true || values.isDirectory == true && item.format == .rtfd
                if isFile, !isHidden, item.format != nil { found.append(item) } else { skipped += 1 }
            }
            items += found.sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
        }
    }

    /// Every directly selected file must support a format. From folders one suitable file is enough.
    public var outputs: [FileFormat] {
        let direct = items.filter { $0.root == nil }
        guard direct.isEmpty else { return FormatCatalog.outputs(for: direct.map(\.format)) }
        return FormatCatalog.anyOutputs(for: items.compactMap(\.format))
    }

    /// Drops the files from folders that cannot become `output`.
    public mutating func keepConvertible(to output: FileFormat) {
        let before = items.count
        items.removeAll { $0.root != nil && !FormatCatalog.outputs(for: [$0.format]).contains(output) }
        skipped += before - items.count
    }

    /// Links and packages count as files, so they are refused later with a clear reason.
    private static func isSearchable(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
        do {
            let values = try url.resourceValues(forKeys: keys)
            return values.isDirectory == true && values.isPackage != true
        } catch { return false }
    }
}
