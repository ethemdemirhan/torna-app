import Foundation
import Observability

/// Keys that can open a wheel during a drag.
public enum WheelKey: String, Sendable, CaseIterable { case shift, control, option, command }

/// Which key opens which wheel. Two wheels never share a key.
public struct WheelKeys: Sendable, Equatable {
    /// Finder uses Command to move. A drop on the wheel never reaches Finder, so the two do not collide.
    public static let standard = WheelKeys(keys: [.convert: .shift, .tools: .command, .actions: .control])
    private var keys: [WheelKind: WheelKey]

    init(keys: [WheelKind: WheelKey]) { self.keys = keys }

    public subscript(_ kind: WheelKind) -> WheelKey? { keys[kind] }

    /// Nil switches the wheel off. A wheel that already has `key` takes the old key of this one.
    public mutating func set(_ key: WheelKey?, for kind: WheelKind) {
        if let key, let other = keys.first(where: { $0.value == key && $0.key != kind })?.key { keys[other] = keys[kind] }
        keys[kind] = key
    }

    /// Two keys at once belong to Finder's own shortcuts, so they open nothing.
    public func kind(pressed: Set<WheelKey>) -> WheelKind? {
        guard pressed.count == 1, let key = pressed.first else { return nil }
        return keys.first { $0.value == key }?.key
    }
}

/// Compared with the size the wheel was drawn for.
public enum WheelSize: String, Sendable, CaseIterable {
    case small, medium, large
    public var scale: Double { switch self { case .small: 0.8; case .medium: 1; case .large: 1.35 } }
}

/// The user's choices about the wheels.
@MainActor
public final class WheelPreferences {
    private static let off = "off"
    private static let sizeKey = "wheelSize"
    private static let hiddenFormatsKey = "wheelHiddenFormats"
    private static let hiddenActionsKey = "wheelHiddenActions"
    private static let hiddenToolsKey = "wheelHiddenTools"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    private static func name(_ kind: WheelKind) -> String { "wheelKey.\(kind.rawValue)" }

    public var keys: WheelKeys {
        get {
            var keys = WheelKeys(keys: [:])
            for kind in WheelKind.allCases {
                let stored = defaults.string(forKey: Self.name(kind))
                if stored == Self.off { continue }
                let key = stored.flatMap(WheelKey.init(rawValue:)) ?? WheelKeys.standard[kind]
                // Damaged settings could name one key twice. The first wheel keeps it.
                if let key, !WheelKind.allCases.contains(where: { keys[$0] == key }) { keys.set(key, for: kind) }
            }
            return keys
        }
        set { for kind in WheelKind.allCases { defaults.set(newValue[kind]?.rawValue ?? Self.off, forKey: Self.name(kind)) } }
    }

    public var size: WheelSize {
        get { defaults.string(forKey: Self.sizeKey).flatMap(WheelSize.init(rawValue:)) ?? .medium }
        set { defaults.set(newValue.rawValue, forKey: Self.sizeKey) }
    }

    /// Stored as what is hidden, so slices added by a later version appear on their own.
    public var hiddenFormats: Set<FileFormat> {
        get { Set((defaults.stringArray(forKey: Self.hiddenFormatsKey) ?? []).compactMap(FileFormat.init(rawValue:))) }
        set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: Self.hiddenFormatsKey) }
    }

    public var hiddenTools: Set<Tool> {
        get { Set((defaults.stringArray(forKey: Self.hiddenToolsKey) ?? []).compactMap(Tool.init(rawValue:))) }
        set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: Self.hiddenToolsKey) }
    }

    public var hiddenActions: Set<FileAction> {
        get { Set((defaults.stringArray(forKey: Self.hiddenActionsKey) ?? []).compactMap(FileAction.init(rawValue:))) }
        set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: Self.hiddenActionsKey) }
    }
}
