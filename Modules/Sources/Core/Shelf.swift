import Foundation

/// References to files the user put aside. Nothing here touches the files, and nothing is saved.
public struct Shelf: Sendable, Equatable {
    public struct Item: Sendable, Identifiable, Equatable {
        public let id: UUID
        public let url: URL
    }

    public static let maximumItems = 500
    public private(set) var items: [Item] = []

    public init() {}

    /// Returns false when some files did not fit. A file that is already here is not added twice.
    @discardableResult
    public mutating func add(_ urls: [URL]) -> Bool {
        for url in urls {
            guard !items.contains(where: { Self.isSame($0.url, url) }) else { continue }
            guard items.count < Self.maximumItems else { return false }
            items.append(Item(id: UUID(), url: url))
        }
        return true
    }

    public func contains(_ url: URL) -> Bool { items.contains { Self.isSame($0.url, url) } }

    /// Puts a result behind its original when that is on the shelf, so it can be dragged on from there.
    /// Returns false when there was no room for it.
    @discardableResult
    public mutating func addResult(_ result: URL, of original: URL) -> Bool {
        guard let index = items.firstIndex(where: { Self.isSame($0.url, original) }),
              !contains(result) else { return true }
        guard items.count < Self.maximumItems else { return false }
        items.insert(Item(id: UUID(), url: result), at: index + 1)
        return true
    }

    public mutating func remove(_ ids: Set<UUID>) { items.removeAll { ids.contains($0.id) } }

    /// Keeps the shelf correct after this app has moved a file itself.
    public mutating func replace(_ old: URL, with new: URL) {
        guard let index = items.firstIndex(where: { Self.isSame($0.url, old) }) else { return }
        items[index] = Item(id: items[index].id, url: new)
    }

    private static func isSame(_ left: URL, _ right: URL) -> Bool {
        left.standardizedFileURL.path == right.standardizedFileURL.path
    }
}
