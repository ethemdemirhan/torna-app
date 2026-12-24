import Foundation
import Observability
import ToolPlan

/// Messages are size-limited JSON plus file descriptors. No object graphs cross the border.
@objc protocol ConversionServiceXPC {
    func perform(_ request: Data, sources: [FileHandle], reply: @escaping @Sendable (Data, FileHandle?) -> Void)
}

@objc protocol ServiceEventReceiverXPC {
    /// Sent before the source is touched, so the client can tell a lost request from a crash.
    func accepted()
    func receive(_ record: Data)
    /// Thousandths of the whole request.
    func progress(_ permille: Int)
}

public enum ServiceAction: String, Sendable, Codable {
    case convert
    /// Returns raw pixels, see `RawPicture`. `output` is not used.
    case preview
    /// Returns a small `RawPicture` of every PDF page, one part each.
    case pages
    /// Applies `plan` to all sources.
    case tool
}

public struct ServiceRequest: Sendable, Codable, Equatable {
    public let version: Int
    public let action: ServiceAction
    public let declared: FileFormat
    public let output: FileFormat
    /// Formats of the sources after the first one. Only tools use more than one source.
    public let others: [FileFormat]
    public let plan: ToolPlan?
    /// Kept in memory only. Never written to a file or a log.
    public let password: String?
    /// From 0.05 to 1. Nil means the usual one of the format.
    public let quality: Double?
    public let trace: TraceContext

    public init(
        action: ServiceAction, declared: FileFormat, output: FileFormat, others: [FileFormat] = [], plan: ToolPlan? = nil,
        password: String? = nil, quality: Double? = nil, trace: TraceContext
    ) {
        version = Wire.version
        self.action = action
        self.declared = declared
        self.output = output
        self.others = others
        self.plan = plan
        self.password = password
        self.quality = quality
        self.trace = trace
    }
}

/// Reports how far the current request is, from 0 to 1. Set by the host while a handler runs.
public enum ServiceProgress {
    @TaskLocal public static var report: @Sendable (Double) -> Void = { _ in }
}

/// The output is an open descriptor of an already deleted file, so nothing is left behind.
public struct ServiceOutput: Sendable {
    public let handle: FileHandle
    /// Sizes of the files that follow each other in `handle`. Empty when it is a single file.
    public let parts: [Int64]
    public let notices: [ConversionNotice]

    public init(handle: FileHandle, parts: [Int64] = [], notices: [ConversionNotice]) {
        self.handle = handle
        self.parts = parts
        self.notices = notices
    }
}

struct ServiceResponse: Codable, Equatable {
    let version: Int
    let errorCode: ErrorCode?
    let wasCancelled: Bool
    let parts: [Int64]
    let notices: [ConversionNotice]
    /// The reply can overtake the last events, so the client waits for this many.
    var eventCount = 0

    init(errorCode: ErrorCode? = nil, wasCancelled: Bool = false, parts: [Int64] = [], notices: [ConversionNotice] = []) {
        version = Wire.version
        self.parts = parts
        self.errorCode = errorCode
        self.wasCancelled = wasCancelled
        self.notices = notices
    }
}

enum Wire {
    static let version = 4
    static let maximumMessageBytes = 16_384
    /// Room for drawings with many points.
    static let maximumRequestBytes = 2_000_000
    static let maximumPasswordLength = 1_000
    /// Room for the sizes of 2,000 pages.
    static let maximumResponseBytes = 65_536

    /// Arrays need their classes named, or the decoder would accept any object.
    static func serviceInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: ConversionServiceXPC.self)
        let selector = #selector(ConversionServiceXPC.perform(_:sources:reply:))
        if let classes = NSSet(array: [NSArray.self, FileHandle.self]) as? Set<AnyHashable> {
            interface.setClasses(classes, for: selector, argumentIndex: 1, ofReply: false)
        }
        return interface
    }

    static func encode(_ value: some Encodable) throws -> Data {
        do { return try JSONEncoder().encode(value) } catch { throw CodedError(.serviceProtocolError) }
    }

    static func request(_ data: Data) throws -> ServiceRequest {
        let request: ServiceRequest = try decode(data, maximumBytes: maximumRequestBytes)
        guard request.version == version, (request.plan != nil) == (request.action == .tool),
              request.password.map({ $0.count <= maximumPasswordLength }) ?? true,
              request.quality.map({ (0.05...1).contains($0) }) ?? true,
              request.others.isEmpty || request.plan?.joinsFiles == true else { throw CodedError(.serviceProtocolError) }
        try request.plan?.validate()
        return request
    }

    static func response(_ data: Data) throws -> ServiceResponse {
        let response: ServiceResponse = try decode(data, maximumBytes: maximumResponseBytes)
        guard response.version == version else { throw CodedError(.serviceProtocolError) }
        return response
    }

    private static func decode<Value: Decodable>(_ data: Data, maximumBytes: Int) throws -> Value {
        guard data.count <= maximumBytes else { throw CodedError(.serviceProtocolError) }
        do { return try JSONDecoder().decode(Value.self, from: data) } catch { throw CodedError(.serviceProtocolError) }
    }
}
