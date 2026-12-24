import Foundation
import Observability

/// What Read QR Code and Metadata found. The service writes it as JSON, the app shows it and never logs it.
public struct ToolReport: Sendable, Codable, Equatable {
    public struct Entry: Sendable, Codable, Equatable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public static let maximumBytes = 5_000_000
    public static let maximumEntries = 1_000
    public var entries: [Entry]
    /// Current texts of the fields that can be edited.
    public var fields: [MetadataField: String]
    public var hasLocation: Bool
    public var media: MediaFacts?

    public init(entries: [Entry], fields: [MetadataField: String] = [:], hasLocation: Bool = false, media: MediaFacts? = nil) {
        self.entries = Array(entries.prefix(Self.maximumEntries))
        self.fields = fields
        self.hasLocation = hasLocation
        self.media = media
    }

    /// The service is not trusted, so size and shape are checked.
    public init(reading data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw CodedError(.serviceProtocolError) }
        do { self = try JSONDecoder().decode(Self.self, from: data) } catch { throw CodedError(.serviceProtocolError) }
        guard entries.count <= Self.maximumEntries, media?.isValid ?? true else { throw CodedError(.serviceProtocolError) }
    }
}
