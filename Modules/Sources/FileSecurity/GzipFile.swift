import Foundation
import Observability
import zlib

public enum GzipFile {
    public static let signature = Data([0x1F, 0x8B, 0x08])
    private static let largeFile: Int64 = 10_000_000
    private static let chunk = 1 << 18

    /// Unpacks everything into `target` and stops as soon as a limit is reached. The checksum is always compared.
    public static func unpack(_ handle: FileHandle, to target: FileHandle, limits: Limits, progress: (Double) -> Void) throws -> Int64 {
        let size = try FileAccess.regularFileSize(handle)
        var stream = z_stream()
        // 31: only the form with header and checksum.
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw CodedError(.internalError) }
        defer { inflateEnd(&stream) }
        var (position, written): (Int64, Int64) = (0, 0)
        var output = [UInt8](repeating: 0, count: chunk)
        var isComplete = false
        reading: while position < size {
            try Task.checkCancellation()
            var input = [UInt8](try FileAccess.read(handle, at: position, count: chunk))
            guard !input.isEmpty else { break }
            var used = 0
            while used < input.count {
                // Several packed files may follow each other and count as one. Anything else at the end is only filling.
                if isComplete {
                    // The start of the next one may be cut here. Then it is read again.
                    if used > 0, input.count - used < signature.count { break }
                    guard input[used...].starts(with: signature) else { break reading }
                    guard inflateReset(&stream) == Z_OK else { throw CodedError(.internalError) }
                    isComplete = false
                }
                let (status, consumed, produced) = input.withUnsafeMutableBufferPointer { source in
                    output.withUnsafeMutableBufferPointer { result in
                        stream.next_in = source.baseAddress.map { $0 + used }
                        stream.avail_in = uInt(source.count - used)
                        stream.next_out = result.baseAddress
                        stream.avail_out = uInt(result.count)
                        let status = inflate(&stream, Z_NO_FLUSH)
                        return (status, source.count - used - Int(stream.avail_in), result.count - Int(stream.avail_out))
                    }
                }
                (stream.next_in, stream.next_out) = (nil, nil)
                guard status == Z_OK || status == Z_STREAM_END, consumed > 0 || produced > 0 else { throw CodedError(.inputDamaged) }
                used += consumed
                written += Int64(produced)
                guard written <= limits.extractedBytes else { throw CodedError(.inputTooLarge) }
                guard written <= largeFile || written <= (position + Int64(used)) * limits.archiveRatio else { throw CodedError(.inputArchiveUnsafe) }
                if produced > 0 { do { try target.write(contentsOf: output[..<produced]) } catch { throw CodedError(.diskFull) } }
                isComplete = status == Z_STREAM_END
            }
            position += Int64(used)
            progress(Double(position) / Double(size))
        }
        guard isComplete else { throw CodedError(.inputDamaged) }
        return written
    }

    /// The name that the packing program stored, without any folders.
    public static func name(_ handle: FileHandle) throws -> String? {
        let head = [UInt8](try FileAccess.read(handle, at: 0, count: 4_096))
        guard head.count > 10, head[3] & 8 != 0 else { return nil }
        var start = 10
        if head[3] & 4 != 0 {
            guard head.count > 12 else { return nil }
            start += 2 + Int(head[10]) + Int(head[11]) << 8
        }
        guard start < head.count, let end = head[start...].firstIndex(of: 0) else { return nil }
        let text = String(bytes: head[start..<end], encoding: .utf8) ?? String(bytes: head[start..<end], encoding: .isoLatin1)
        return text?.split(separator: "/").last.map(String.init)
    }
}
