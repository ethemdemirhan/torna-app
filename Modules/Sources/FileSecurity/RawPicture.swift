import Foundation
import Observability

/// Width and height as 32-bit little-endian numbers, then 8-bit RGBA rows with premultiplied alpha in sRGB.
/// There is nothing to parse, so a hostile file has no format to attack the app with.
public struct RawPicture: Sendable, Equatable {
    static let headerBytes = 8
    public let width: Int
    public let height: Int
    public let pixels: Data

    public init(width: Int, height: Int, pixels: Data) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public func encoded() -> Data {
        var data = Data()
        for value in [width, height] { data += (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        return data + pixels
    }

    /// The service is not trusted: sizes are checked before any memory is reserved for them.
    public init(reading handle: FileHandle, maximumSide: Int) throws {
        try self.init(reading: handle, range: 0..<(try FileAccess.regularFileSize(handle)), maximumSide: maximumSide)
    }

    /// Several pictures that follow each other. `parts` are their sizes.
    public static func list(reading handle: FileHandle, parts: [Int64], maximumSide: Int) throws -> [RawPicture] {
        let size = try FileAccess.regularFileSize(handle)
        var start: Int64 = 0
        let pictures = try parts.map { part in
            guard part > 0, part <= size - start else { throw CodedError(.serviceProtocolError) }
            defer { start += part }
            return try RawPicture(reading: handle, range: start..<(start + part), maximumSide: maximumSide)
        }
        guard start == size else { throw CodedError(.serviceProtocolError) }
        return pictures
    }

    private init(reading handle: FileHandle, range: Range<Int64>, maximumSide: Int) throws {
        let header = try FileAccess.read(handle, at: range.lowerBound, count: Self.headerBytes)
        guard header.count == Self.headerBytes else { throw CodedError(.serviceProtocolError) }
        func number(_ start: Int) -> Int { (0..<4).reduce(0) { $0 | Int(header[header.startIndex + start + $1]) << (8 * $1) } }
        (width, height) = (number(0), number(4))
        guard (1...maximumSide).contains(width), (1...maximumSide).contains(height),
              Int64(range.count) == Int64(Self.headerBytes + width * height * 4)
        else { throw CodedError(.serviceProtocolError) }
        pixels = try FileAccess.read(handle, at: range.lowerBound + Int64(Self.headerBytes), count: width * height * 4)
        guard pixels.count == width * height * 4 else { throw CodedError(.serviceProtocolError) }
    }
}
