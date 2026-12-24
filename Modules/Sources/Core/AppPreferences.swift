import FileSecurity
import Foundation
import Observability

public enum AppAppearance: String, Sendable, CaseIterable { case system, light, dark }

/// Choices that belong to no other part. Damaged values are read as the usual ones.
@MainActor
public final class AppPreferences {
    public static let qualityRange = 0.1...1.0
    public static let retentionDays = [1, 7, 14, 30, 90]
    public static let logMegabytes = [1, 5, 20]
    static let appearanceKey = "appearance", qualityKey = "formatQualities"
    static let retentionKey = "logRetentionDays", sizeKey = "logFileMegabytes"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    public var appearance: AppAppearance {
        get { defaults.string(forKey: Self.appearanceKey).flatMap(AppAppearance.init(rawValue:)) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: Self.appearanceKey) }
    }

    /// Only what differs from the usual quality is stored.
    public var qualities: [FileFormat: Double] {
        get {
            let stored = defaults.dictionary(forKey: Self.qualityKey) ?? [:]
            return stored.reduce(into: [:]) { result, entry in
                guard let format = FileFormat(rawValue: entry.key), FormatCatalog.qualities[format] != nil,
                      let value = entry.value as? Double, Self.qualityRange.contains(value) else { return }
                result[format] = value
            }
        }
        set {
            let changed = newValue.filter { FormatCatalog.qualities[$0.key] != $0.value }
            defaults.set(Dictionary(uniqueKeysWithValues: changed.map { ($0.key.rawValue, $0.value) }), forKey: Self.qualityKey)
        }
    }

    public var logPolicy: FileLogSink.Policy {
        get {
            let usual = FileLogSink.Policy()
            let (days, size) = (defaults.integer(forKey: Self.retentionKey), defaults.integer(forKey: Self.sizeKey))
            return FileLogSink.Policy(
                maximumFileBytes: Self.logMegabytes.contains(size) ? size * 1_000_000 : usual.maximumFileBytes,
                retentionDays: Self.retentionDays.contains(days) ? days : usual.retentionDays)
        }
        set {
            defaults.set(newValue.retentionDays, forKey: Self.retentionKey)
            defaults.set(newValue.maximumFileBytes / 1_000_000, forKey: Self.sizeKey)
        }
    }
}
