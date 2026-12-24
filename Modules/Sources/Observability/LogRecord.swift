import Foundation

/// The complete allowlist of optional fields. Adding a field here is a privacy decision.
public struct LogFields: Sendable, Codable, Equatable {
    public var step: LogStep?
    public var outcome: LogOutcome?
    public var errorCode: ErrorCode?
    public var inputFormat: FileFormat?
    public var outputFormat: FileFormat?
    public var inputBytes: Int64?
    public var outputBytes: Int64?
    public var durationMs: Int64?
    public var jobCount: Int?
    public var completedCount: Int?
    public var failedCount: Int?
    public var cancelledCount: Int?
    public var recordCount: Int?
    public var skippedCount: Int?
    public var action: FileAction?
    public var tool: Tool?
    public var wheel: WheelKind?

    public init(
        step: LogStep? = nil, outcome: LogOutcome? = nil, errorCode: ErrorCode? = nil,
        inputFormat: FileFormat? = nil, outputFormat: FileFormat? = nil,
        inputBytes: Int64? = nil, outputBytes: Int64? = nil, durationMs: Int64? = nil,
        jobCount: Int? = nil, completedCount: Int? = nil, failedCount: Int? = nil,
        cancelledCount: Int? = nil, recordCount: Int? = nil, skippedCount: Int? = nil,
        action: FileAction? = nil, tool: Tool? = nil, wheel: WheelKind? = nil
    ) {
        self.step = step
        self.outcome = outcome
        self.errorCode = errorCode
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.inputBytes = inputBytes
        self.outputBytes = outputBytes
        self.durationMs = durationMs
        self.jobCount = jobCount
        self.completedCount = completedCount
        self.failedCount = failedCount
        self.cancelledCount = cancelledCount
        self.recordCount = recordCount
        self.skippedCount = skippedCount
        self.action = action
        self.tool = tool
        self.wheel = wheel
    }
}

/// Dotted number such as "0.1.0". Anything else becomes "unknown".
public struct VersionText: Sendable, Codable, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ text: String) {
        let valid = (1...20).contains(text.utf8.count)
            && text.utf8.allSatisfy { (48...57).contains($0) || $0 == 46 }
        description = valid ? text : "unknown"
    }

    public init(from decoder: any Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public struct LogEnvironment: Sendable, Equatable {
    public let appVersion: VersionText
    public let osVersion: VersionText

    public init(appVersion: String, osVersion: String) {
        self.appVersion = VersionText(appVersion)
        self.osVersion = VersionText(osVersion)
    }

    public static func current(_ bundle: Bundle = .main) -> LogEnvironment {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return LogEnvironment(
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            osVersion: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
    }
}

public struct LogRecord: Sendable, Codable, Equatable {
    public static let schemaVersion = 1

    public let timestamp: Date
    public let level: LogLevel
    public let event: EventName
    public let component: LogComponent
    public let trace: TraceContext?
    public let fields: LogFields
    public let environment: LogEnvironment

    /// Always derived, never taken from a caller or from the service.
    public var message: String {
        if let code = fields.errorCode { return code.message }
        if event == .stepFinished, let step = fields.step { return step.message }
        return event.message
    }

    private enum Key: String, CodingKey {
        case schemaVersion, timestamp, level, event, message, traceId, spanId, parentSpanId, jobId
        case component, appVersion, osVersion
    }

    public init(
        timestamp: Date, level: LogLevel, event: EventName, component: LogComponent,
        trace: TraceContext?, fields: LogFields, environment: LogEnvironment
    ) {
        self.timestamp = timestamp
        self.level = level
        self.event = event
        self.component = component
        self.trace = trace
        self.fields = fields
        self.environment = environment
    }

    private static let timeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(Self.schemaVersion, forKey: .schemaVersion)
        try container.encode(timestamp.formatted(Self.timeStyle), forKey: .timestamp)
        try container.encode(level, forKey: .level)
        try container.encode(event, forKey: .event)
        try container.encode(message, forKey: .message)
        try container.encode(component, forKey: .component)
        try container.encode(environment.appVersion, forKey: .appVersion)
        try container.encode(environment.osVersion, forKey: .osVersion)
        try trace?.encode(to: encoder)
        try fields.encode(to: encoder)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard try container.decode(Int.self, forKey: .schemaVersion) == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: container, debugDescription: "Unknown schema version")
        }
        timestamp = try Date(try container.decode(String.self, forKey: .timestamp), strategy: Self.timeStyle)
        level = try container.decode(LogLevel.self, forKey: .level)
        event = try container.decode(EventName.self, forKey: .event)
        component = try container.decode(LogComponent.self, forKey: .component)
        trace = container.contains(.traceId) ? try TraceContext(from: decoder) : nil
        fields = try LogFields(from: decoder)
        environment = LogEnvironment(
            appVersion: try container.decode(String.self, forKey: .appVersion),
            osVersion: try container.decode(String.self, forKey: .osVersion))
    }

    /// One line, without the trailing newline. The JSON encoder escapes control characters.
    public func jsonLine() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
