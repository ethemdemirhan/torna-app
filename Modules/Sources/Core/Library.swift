import FileSecurity
import Foundation
import Observability

/// A file as history remembers it. Holds a name and path, so it must never reach the log.
public struct FileReference: Codable, Sendable, Equatable {
    public enum Location: Sendable, Equatable {
        case present(URL), moved(URL)
        /// Deleted, or in the Trash.
        case missing
    }

    public let path: String
    /// Follows the file when it is renamed or moved. Nil when macOS refused to create one.
    let bookmark: Data?
    public var name: String { (path as NSString).lastPathComponent }

    /// Call while the app may still read the file.
    public init(_ url: URL, coder: BookmarkCoder = .readOnly) {
        path = url.path(percentEncoded: false)
        // Without a bookmark the file still appears in the list, only its location is checked by path.
        do { bookmark = try coder.encode(url) } catch { bookmark = nil }
    }

    /// The URL of a found file carries permission to read it until the app quits.
    public func locate(coder: BookmarkCoder = .readOnly) -> Location {
        var url = URL(filePath: path)
        if let bookmark {
            do { url = try coder.decode(bookmark).url } catch { return .missing }
            _ = url.startAccessingSecurityScopedResource()
        }
        let current = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: current), !current.contains("/.Trash/") else { return .missing }
        // "/tmp" and "/private/tmp" are the same place.
        let isSame = url.resolvingSymlinksInPath().path == URL(filePath: path).resolvingSymlinksInPath().path
        return isSame ? .present(url) : .moved(url)
    }
}

public struct LibraryRecord: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: Codable, Sendable, Equatable {
        case conversion(FileFormat)
        case action(FileAction)
        case tool(Tool)
    }

    public struct Item: Codable, Sendable, Equatable {
        /// Nil for clipboard content, which never was a file.
        public let source: FileReference?
        public let output: FileReference?
        public let isCompleted: Bool

        public init(source: FileReference?, output: FileReference?, isCompleted: Bool) {
            self.source = source
            self.output = output
            self.isCompleted = isCompleted
        }

        public var shown: FileReference? { output ?? source }
    }

    public static let maximumItems = 50
    public let id: UUID
    public let date: Date
    public let kind: Kind
    public let items: [Item]
    /// All files of the operation, also those that were not kept.
    public let fileCount: Int

    public init(date: Date = Date(), kind: Kind, items: [Item], fileCount: Int? = nil) {
        id = UUID()
        self.date = date
        self.kind = kind
        self.items = Array(items.prefix(Self.maximumItems))
        self.fileCount = fileCount ?? items.count
    }

    /// Ignores case and accents in the user's language, so "ISTANBUL" also finds "ıstanbul" in Turkish.
    public func matches(_ search: String, locale: Locale) -> Bool {
        search.isEmpty || items.contains { item in
            [item.source, item.output].contains {
                $0?.name.range(of: search, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil
            }
        }
    }
}

/// The last operations in one private file inside the app's container.
@MainActor
public final class LibraryStore {
    public static let maximumRecords = 50
    private static let maximumBytes: Int64 = 50_000_000
    static let enabledKey = "historyEnabled"
    private let folder: URL
    private let defaults: UserDefaults
    private let log: EventLog
    private var file: URL { folder.appending(path: "library.json") }
    public private(set) var records: [LibraryRecord] = []

    public init(folder: URL, defaults: UserDefaults, log: EventLog) {
        self.folder = folder
        self.defaults = defaults
        self.log = log
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let opened = try FileAccess.open(file, maximumBytes: Self.maximumBytes)
            let data = try opened.handle.readToEnd() ?? Data()
            records = Array(try JSONDecoder().decode([LibraryRecord].self, from: data).prefix(Self.maximumRecords))
        } catch { log.emit(.libraryReadFailed, .library, trace: nil) }
    }

    public var isEnabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            guard newValue != isEnabled else { return }
            defaults.set(newValue, forKey: Self.enabledKey)
            log.emit(.historyChanged, .library, trace: nil)
        }
    }

    public func add(_ record: LibraryRecord) {
        guard isEnabled, !record.items.isEmpty else { return }
        records = Array(([record] + records).prefix(Self.maximumRecords))
        save()
    }

    public func remove(_ id: UUID) {
        records.removeAll { $0.id == id }
        save()
    }

    public func removeAll() {
        records = []
        save()
    }

    private func save() {
        do {
            let manager = FileManager.default
            if records.isEmpty {
                if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
                return
            }
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Written aside first, so a crash never leaves half a history. The mode is set before any content.
            let new = folder.appending(path: "library-\(UUID().uuidString).tmp")
            guard manager.createFile(atPath: new.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CodedError(.outputWriteFailed) }
            do {
                let handle = try FileHandle(forWritingTo: new)
                try handle.write(contentsOf: JSONEncoder().encode(records))
                try handle.close()
                guard rename(new.path, file.path) == 0 else { throw CodedError(.outputWriteFailed) }
            } catch {
                try manager.removeItem(at: new)
                throw error
            }
        } catch { log.emit(.libraryWriteFailed, .library, trace: nil) }
    }
}
