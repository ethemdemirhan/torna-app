import FileSecurity
import Foundation
import Observability

/// Element names of Matroska, the container of MKV and WEBM.
enum Matroska {
    static let header: UInt32 = 0x1A45_DFA3, segment: UInt32 = 0x1853_8067, info: UInt32 = 0x1549_A966, tracks: UInt32 = 0x1654_AE6B
    static let cluster: UInt32 = 0x1F43_B675, cues: UInt32 = 0x1C53_BB6B, seekHead: UInt32 = 0x114D_9B74
    static let time: UInt32 = 0xE7, simpleBlock: UInt32 = 0xA3, blockGroup: UInt32 = 0xA0, block: UInt32 = 0xA1
}

/// Finds the frames of a movie. Their content is only read when it is needed.
struct MatroskaFile {
    enum Kind: Int { case video = 1, audio = 2, other = 0 }

    struct Track {
        var number = 0
        var kind = Kind.other
        var codec = ""
        var configuration = Data()
        var isDefault = true
        var isProtected = false
        /// Packed in a way that is not supported.
        var isPacked = false
        /// Bytes that every frame has in common and that are stored only once.
        var prefix = Data()
        var frameNanoseconds = 0
        /// Sound before this time only prepares the decoder.
        var delay = 0
        var width = 0
        var height = 0
        var displayWidth = 0
        var displayHeight = 0
        var colors: (matrix: Int, transfer: Int, primaries: Int, isFull: Bool) = (2, 2, 2, false)
        var rate = 8_000.0
        var channels = 1
        var bits = 0
        var frames: [Frame] = []
    }

    struct Frame {
        let offset: Int
        let length: Int
        /// Nanoseconds.
        let time: Int
        let isKey: Bool
    }

    private static let maximumFrames = 12_000_000
    private static let maximumDepth = 8
    private let data: Data
    private(set) var tracks: [Track] = []
    /// What the file says about its length, in seconds.
    private(set) var statedSeconds = 0.0
    private(set) var hasTitle = false
    private var scale = 1_000_000

    /// `mostFrames` ends the search early, for previews.
    init(_ url: URL, limits: Limits, mostFrames: Int = .max) throws {
        // The file is a private copy, so nobody can shorten it meanwhile.
        do { data = try Data(contentsOf: url, options: .alwaysMapped) } catch { throw CodedError(.inputDamaged) }
        var position = 0
        let first = try element(&position, data.count)
        guard first.id == Matroska.header, let end = first.end else { throw CodedError(.inputDamaged) }
        var kind = ""
        try children(position..<end) { id, content in if id == 0x4282 { kind = try text(content) } }
        guard ["matroska", "webm"].contains(kind) else { throw CodedError(.inputDamaged) }
        position = end
        try segment(&position, mostFrames)
        guard tracks.contains(where: { $0.kind != .other && !$0.frames.isEmpty }) else { throw CodedError(.inputDamaged) }
        guard seconds <= limits.mediaSeconds else { throw CodedError(.inputTooLong) }
    }

    /// The main picture and the main sound.
    var video: Track? { main(.video) }
    var audio: Track? { main(.audio) }

    private func main(_ kind: Kind) -> Track? {
        let all = tracks.filter { $0.kind == kind && !$0.frames.isEmpty }
        return all.first(where: \.isDefault) ?? all.first
    }

    var seconds: Double {
        let end = [video, audio].compactMap { track in track?.frames.suffix(100).map(\.time).max().map { $0 + (track?.frameNanoseconds ?? 0) } }.max() ?? 0
        return Double(end) / 1e9
    }

    func content(_ frame: Frame, _ track: Track) -> Data { track.prefix + data[frame.offset..<frame.offset + frame.length] }

    // MARK: Elements

    private struct Element {
        let id: UInt32
        /// Recorders that write while they record do not know the length.
        let end: Int?
    }

    private func element(_ position: inout Int, _ limit: Int) throws -> Element {
        guard position < limit, data[position] >= 0x10 else { throw CodedError(.inputDamaged) }
        let idLength = data[position].leadingZeroBitCount + 1
        guard position + idLength < limit else { throw CodedError(.inputDamaged) }
        let id = data[position..<position + idLength].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        position += idLength
        let (size, isUnknown) = try variable(&position, limit)
        if isUnknown { return Element(id: id, end: nil) }
        guard size <= limit - position else { throw CodedError(.inputDamaged) }
        return Element(id: id, end: position + size)
    }

    /// A number whose first bits say how long it is.
    private func variable(_ position: inout Int, _ limit: Int) throws -> (value: Int, isUnknown: Bool) {
        guard position < limit, data[position] != 0 else { throw CodedError(.inputDamaged) }
        let length = data[position].leadingZeroBitCount + 1
        guard position + length <= limit else { throw CodedError(.inputDamaged) }
        var value = Int(data[position]) & (0xFF >> length)
        for index in 1..<max(length, 1) { value = value << 8 | Int(data[position + index]) }
        position += length
        return (value, value == 1 << (7 * length) - 1)
    }

    private func children(_ range: Range<Int>, _ body: (UInt32, Range<Int>) throws -> Void) throws {
        var position = range.lowerBound
        while position < range.upperBound {
            let child = try element(&position, range.upperBound)
            guard let end = child.end else { throw CodedError(.inputDamaged) }
            try body(child.id, position..<end)
            position = end
        }
    }

    private func number(_ range: Range<Int>) throws -> Int {
        guard range.count <= 8 else { throw CodedError(.inputDamaged) }
        return Int(clamping: data[range].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    private func decimal(_ range: Range<Int>) throws -> Double {
        let bits = data[range].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let value = switch range.count {
        case 0: 0.0
        case 4: Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
        case 8: Double(bitPattern: bits)
        default: throw CodedError(.inputDamaged)
        }
        guard value.isFinite else { throw CodedError(.inputDamaged) }
        return value
    }

    private func text(_ range: Range<Int>) throws -> String {
        guard range.count <= 1_000 else { throw CodedError(.inputDamaged) }
        return String(decoding: data[range].prefix { $0 != 0 }, as: UTF8.self)
    }

    // MARK: Parts

    private mutating func segment(_ position: inout Int, _ mostFrames: Int) throws {
        let segment = try element(&position, data.count)
        guard segment.id == Matroska.segment else { throw CodedError(.inputDamaged) }
        let limit = segment.end ?? data.count
        var clusterTime: Int?
        var count = 0
        var elements = 0
        while position < limit, count < mostFrames {
            elements += 1
            if elements % 10_000 == 0 { try Task.checkCancellation() }
            let next = try element(&position, limit)
            // Clusters are entered instead of skipped. So it does not matter whether they name their length.
            if next.id == Matroska.cluster { clusterTime = nil; continue }
            guard let end = next.end else { throw CodedError(.inputDamaged) }
            let content = position..<end
            switch next.id {
            case Matroska.info: try information(content)
            case Matroska.tracks: if tracks.isEmpty { try children(content) { if $0 == 0xAE { try track($1) } } }
            case Matroska.time: clusterTime = try number(content)
            case Matroska.simpleBlock: count += try block(content, clusterTime, isKey: nil)
            case Matroska.blockGroup:
                var place: Range<Int>?
                var isKey = true
                try children(content) { id, part in
                    if id == Matroska.block { place = part }
                    if id == 0xFB { isKey = false }
                }
                if let place { count += try block(place, clusterTime, isKey: isKey) }
            // Another file glued to this one.
            case Matroska.header, Matroska.segment: throw CodedError(.inputDamaged)
            default: break
            }
            guard count <= Self.maximumFrames else { throw CodedError(.inputTooLong) }
            position = end
        }
    }

    private mutating func information(_ range: Range<Int>) throws {
        var length = 0.0
        var (scale, hasTitle) = (1_000_000, false)
        try children(range) { id, content in
            switch id {
            case 0x2AD7B1: scale = try number(content)
            case 0x4489: length = try decimal(content)
            case 0x7BA9: hasTitle = !content.isEmpty
            default: break
            }
        }
        guard (1...1_000_000_000).contains(scale) else { throw CodedError(.inputDamaged) }
        (self.scale, self.hasTitle, statedSeconds) = (scale, hasTitle, length * Double(scale) / 1e9)
    }

    private mutating func track(_ range: Range<Int>) throws {
        var track = Track()
        try children(range) { id, content in
            switch id {
            case 0xD7: track.number = try number(content)
            case 0x83: track.kind = Kind(rawValue: try number(content)) ?? .other
            case 0x86: track.codec = try text(content)
            case 0x63A2: track.configuration = Data(data[content])
            case 0x88: track.isDefault = try number(content) != 0
            case 0x23E383: track.frameNanoseconds = min(try number(content), 10_000_000_000)
            case 0x56AA: track.delay = min(try number(content), 10_000_000_000)
            case 0x6D80: try packing(content, &track)
            case 0xE0: try picture(content, &track)
            case 0xE1:
                try children(content) { id, part in
                    switch id {
                    case 0xB5: track.rate = try decimal(part)
                    case 0x9F: track.channels = try number(part)
                    case 0x6264: track.bits = try number(part)
                    default: break
                    }
                }
            default: break
            }
        }
        guard track.number > 0, tracks.count < 1_000 else { throw CodedError(.inputDamaged) }
        if track.kind == .video {
            guard (1...16_384).contains(track.width), (1...16_384).contains(track.height),
                  max(track.displayWidth, track.displayHeight) < 1 << 31 else { throw CodedError(.inputDamaged) }
        }
        if track.kind == .audio {
            guard (1...64).contains(track.channels), (1_000...768_000).contains(track.rate) else { throw CodedError(.inputDamaged) }
        }
        tracks.append(track)
    }

    private func picture(_ range: Range<Int>, _ track: inout Track) throws {
        try children(range) { id, part in
            switch id {
            case 0xB0: track.width = try number(part)
            case 0xBA: track.height = try number(part)
            case 0x54B0: track.displayWidth = try number(part)
            case 0x54BA: track.displayHeight = try number(part)
            case 0x55B0:
                try children(part) { id, value in
                    switch id {
                    case 0x55B1: track.colors.matrix = min(try number(value), 255)
                    case 0x55B9: track.colors.isFull = try number(value) == 2
                    case 0x55BA: track.colors.transfer = min(try number(value), 255)
                    case 0x55BB: track.colors.primaries = min(try number(value), 255)
                    default: break
                    }
                }
            default: break
            }
        }
    }

    private func packing(_ range: Range<Int>, _ track: inout Track) throws {
        try children(range) { id, encoding in
            guard id == 0x6240 else { return }
            try children(encoding) { id, part in
                switch id {
                case 0x5035: track.isProtected = true
                case 0x5034:
                    var kind = 0
                    var settings = Data()
                    try children(part) { id, value in
                        if id == 0x4254 { kind = try number(value) }
                        if id == 0x4255 { settings = Data(data[value]) }
                    }
                    if kind == 3, settings.count <= 1_000 { track.prefix = settings } else { track.isPacked = true }
                default: break
                }
            }
        }
    }

    // MARK: Frames

    private mutating func block(_ range: Range<Int>, _ clusterTime: Int?, isKey: Bool?) throws -> Int {
        var position = range.lowerBound
        let number = try variable(&position, range.upperBound).value
        guard position + 3 <= range.upperBound, let clusterTime, clusterTime < 1 << 60 else { throw CodedError(.inputDamaged) }
        guard let index = tracks.firstIndex(where: { $0.number == number }), tracks[index].kind != .other else { return 1 }
        let relative = Int(Int16(bitPattern: UInt16(data[position]) << 8 | UInt16(data[position + 1])))
        let flags = data[position + 2]
        position += 3
        let (time, isTooLarge) = max(0, clusterTime + relative).multipliedReportingOverflow(by: scale)
        guard !isTooLarge, time < 1 << 60 else { throw CodedError(.inputDamaged) }
        let sizes = try sizes(&position, range.upperBound, lacing: flags >> 1 & 3)
        for (offset, size) in sizes.enumerated() {
            guard size >= 0, size <= range.upperBound - position else { throw CodedError(.inputDamaged) }
            tracks[index].frames.append(Frame(
                offset: position, length: size, time: time + offset * tracks[index].frameNanoseconds, isKey: isKey ?? (flags & 0x80 != 0)))
            position += size
        }
        return sizes.count
    }

    /// Several small frames can share a block.
    private func sizes(_ position: inout Int, _ limit: Int, lacing: UInt8) throws -> [Int] {
        guard lacing != 0 else { return [limit - position] }
        guard position < limit else { throw CodedError(.inputDamaged) }
        let count = Int(data[position]) + 1
        position += 1
        var sizes: [Int] = []
        switch lacing {
        case 1:
            for _ in 1..<max(count, 1) {
                var size = 0
                while true {
                    guard position < limit else { throw CodedError(.inputDamaged) }
                    let byte = Int(data[position])
                    position += 1
                    size += byte
                    if byte < 255 { break }
                }
                sizes.append(size)
            }
        case 2:
            guard (limit - position) % count == 0 else { throw CodedError(.inputDamaged) }
            return [Int](repeating: (limit - position) / count, count: count)
        default:
            for index in 1..<max(count, 1) {
                let start = position
                let value = try variable(&position, limit).value
                // Only the first size is written in full. The others are differences.
                sizes.append(index == 1 ? value : (sizes.last ?? 0) + value - ((1 << (7 * (position - start) - 1)) - 1))
            }
        }
        guard sizes.allSatisfy({ $0 >= 0 && $0 <= limit }) else { throw CodedError(.inputDamaged) }
        return sizes + [limit - position - sizes.reduce(0, +)]
    }
}
