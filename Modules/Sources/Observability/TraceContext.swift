import Foundation

private func randomHex(bytes count: Int) -> String {
    var bytes = [UInt8](repeating: 0, count: count)
    // W3C Trace Context forbids all-zero identifiers.
    repeat { for index in bytes.indices { bytes[index] = .random(in: .min ... .max) } } while bytes.allSatisfy { $0 == 0 }
    return bytes.map { byte in
        let text = String(byte, radix: 16)
        return byte < 16 ? "0" + text : text
    }.joined()
}

private func isIdentifier(_ text: String, length: Int) -> Bool {
    text.utf8.count == length
        && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        && text.utf8.contains { $0 != 48 }
}

public struct TraceID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let description: String

    public init?(_ text: String) {
        guard isIdentifier(text, length: 32) else { return nil }
        description = text
    }

    private init(trusted: String) { description = trusted }
    public static func random() -> TraceID { TraceID(trusted: randomHex(bytes: 16)) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = TraceID(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid trace ID")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public struct SpanID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let description: String

    public init?(_ text: String) {
        guard isIdentifier(text, length: 16) else { return nil }
        description = text
    }

    private init(trusted: String) { description = trusted }
    public static func random() -> SpanID { SpanID(trusted: randomHex(bytes: 8)) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = SpanID(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid span ID")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// Position of a file inside one operation. Encoded as "job-01".
public struct JobID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let number: Int

    public init?(_ number: Int) {
        guard (1...99_999).contains(number) else { return nil }
        self.number = number
    }

    public var description: String { number < 10 ? "job-0\(number)" : "job-\(number)" }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard text.hasPrefix("job-"), let number = Int(text.dropFirst(4)), let value = JobID(number),
              value.description == text else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid job ID")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public struct TraceContext: Hashable, Sendable, Codable {
    public let traceId: TraceID
    public let spanId: SpanID
    public let parentSpanId: SpanID?
    public let jobId: JobID?

    @TaskLocal public static var current: TraceContext?

    public static func root() -> TraceContext {
        TraceContext(traceId: .random(), spanId: .random(), parentSpanId: nil, jobId: nil)
    }

    public func child(job: JobID? = nil) -> TraceContext {
        TraceContext(traceId: traceId, spanId: .random(), parentSpanId: spanId, jobId: job ?? jobId)
    }
}
