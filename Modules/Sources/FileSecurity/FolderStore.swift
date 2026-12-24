import Foundation

/// Turns folder permissions into storable data. Replaced by a fake in tests.
public struct BookmarkCoder: Sendable {
    public let encode: @Sendable (URL) throws -> Data
    public let decode: @Sendable (Data) throws -> (url: URL, isStale: Bool)

    public init(
        encode: @escaping @Sendable (URL) throws -> Data, decode: @escaping @Sendable (Data) throws -> (url: URL, isStale: Bool)
    ) {
        self.encode = encode
        self.decode = decode
    }

    /// For single files in the history, which are only read again.
    public static let readOnly = BookmarkCoder(
        encode: { try $0.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]) },
        decode: { data in
            var isStale = false
            // Looking at the history may not mount a disk or ask for a server password.
            let url = try URL(
                resolvingBookmarkData: data, options: [.withSecurityScope, .withoutMounting, .withoutUI], relativeTo: nil,
                bookmarkDataIsStale: &isStale)
            return (url, isStale)
        })

    public static let securityScoped = BookmarkCoder(
        encode: { try $0.bookmarkData(options: .withSecurityScope) },
        decode: { data in
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
            return (url, isStale)
        })
}

/// Remembers folders the user has allowed. Bookmarks contain paths and stay inside the app's container.
@MainActor
public final class FolderStore {
    public static let allowedKey = "allowedFolders"
    /// Holds the one folder for pasted content.
    public static let pasteKey = "pasteFolder"
    /// Holds the one folder for all results, when they do not go next to their originals.
    public static let outputKey = "outputFolder"
    private let key: String
    private static let maximumCount = 200
    private let defaults: UserDefaults
    private let coder: BookmarkCoder

    public init(defaults: UserDefaults, key: String = FolderStore.allowedKey, coder: BookmarkCoder = .securityScoped) {
        self.defaults = defaults
        self.key = key
        self.coder = coder
    }

    /// Returns the allowed folder that contains `folder`, or nil when the user has to be asked.
    public func grant(covering folder: URL) -> URL? {
        var kept: [Data] = []
        var match: URL?
        for data in stored {
            let resolved: (url: URL, isStale: Bool)
            // A folder that no longer resolves was deleted. Dropping it only means asking again.
            do { resolved = try coder.decode(data) } catch { continue }
            var current = data
            if resolved.isStale {
                do { current = try coder.encode(resolved.url) } catch { continue }
            }
            kept.append(current)
            if match == nil, Self.covers(resolved.url, folder) { match = resolved.url }
        }
        if kept != stored { defaults.set(kept, forKey: key) }
        return match
    }

    /// The folder that was remembered last, or nil when it was deleted since.
    public var latest: URL? {
        guard let data = stored.first else { return nil }
        // A failed lookup only means asking again.
        do { return try coder.decode(data).url } catch { return nil }
    }

    public func remember(_ folder: URL) throws {
        let data = try coder.encode(folder)
        defaults.set(Array(([data] + stored).prefix(Self.maximumCount)), forKey: key)
    }

    public func forget() { defaults.removeObject(forKey: key) }

    /// Compares whole path components, so "/a/bc" is not inside "/a/b".
    public nonisolated static func covers(_ allowed: URL, _ folder: URL) -> Bool {
        let outer = allowed.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let inner = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return inner.starts(with: outer)
    }

    private var stored: [Data] { defaults.array(forKey: key) as? [Data] ?? [] }
}
