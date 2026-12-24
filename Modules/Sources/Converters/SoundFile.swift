import AudioToolbox
import AVFoundation
import FileSecurity
import Foundation
import Observability

/// Texts that every compressed sound format can hold.
struct SoundTags: Equatable {
    static let maximumLength = 1_000
    var title: String?
    var artist: String?
    var album: String?
    /// A cover, a year, a comment or anything else that is not carried over.
    var hasMore = false
    var isEmpty: Bool { title == nil && artist == nil && album == nil }

    static func clean(_ text: String?) -> String? {
        guard let text = text?.replacing("\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(maximumLength))
    }
}

/// Reads MP3, FLAC, OGG and OPUS files. They hold one sound and never point to other files.
struct SoundFile {
    static let formats: Set<FileFormat> = [.mp3, .flac, .ogg, .opus]
    private static let framesPerStep: AVAudioFrameCount = 32_768

    let rate: Double
    let channels: Int
    let bits: Int
    let seconds: Double
    let tags: SoundTags
    private let url: URL
    private let length: Int64

    init(_ url: URL, limits: Limits, failure: ErrorCode = .inputDamaged) throws {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw CodedError(failure) }
        (self.url, length) = (url, file.length)
        let format = file.processingFormat
        guard (1...64).contains(format.channelCount), (1_000...768_000).contains(format.sampleRate), file.length > 0
        else { throw CodedError(failure) }
        (rate, channels) = (format.sampleRate, Int(format.channelCount))
        seconds = Double(file.length) / format.sampleRate
        guard seconds <= limits.mediaSeconds else { throw CodedError(.inputTooLong) }
        let source = file.fileFormat.streamDescription.pointee
        // FLAC writes 1 for 16 bits. The larger numbers stand for 20, 24 and 32 bits.
        bits = source.mFormatID == kAudioFormatFLAC && source.mFormatFlags > 1 ? 24 : 16
        tags = Self.tags(url)
    }

    /// Hands over the decoded sound in small steps.
    func read(progress: @Sendable (Double) -> Void, _ body: (AVAudioPCMBuffer) throws -> Void) throws {
        // Opened again every time. Going back to the start ends the process when a file is damaged,
        // because AVAudioFile then throws an exception that Swift cannot catch.
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw CodedError(.inputDamaged) }
        var frames: Int64 = 0
        while frames < length, try autoreleasepool(invoking: {
            try OwnThread.checkCancellation()
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: Self.framesPerStep)
            else { throw CodedError(.conversionFailed) }
            do { try file.read(into: buffer) } catch { throw CodedError(.inputDamaged) }
            guard buffer.frameLength > 0 else { return false }
            frames += Int64(buffer.frameLength)
            try body(buffer)
            progress(Double(frames) / Double(length))
            return true
        }) {}
        // A file that was cut still names its full length.
        guard Double(length - frames) <= max(0.1 * rate, Double(length) * 0.01) else { throw CodedError(.inputDamaged) }
    }

    private static func tags(_ url: URL) -> SoundTags {
        var tags = SoundTags()
        var opened: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &opened) == noErr, let opened else { return tags }
        defer { AudioFileClose(opened) }
        var size: UInt32 = 0
        if AudioFileGetPropertyInfo(opened, kAudioFilePropertyAlbumArtwork, &size, nil) == noErr, size > 0 {
            var cover: Unmanaged<CFData>?
            size = UInt32(MemoryLayout.size(ofValue: cover))
            if AudioFileGetProperty(opened, kAudioFilePropertyAlbumArtwork, &size, &cover) == noErr,
               let data = cover?.takeRetainedValue(), CFDataGetLength(data) > 0 { tags.hasMore = true }
        }
        var found: Unmanaged<CFDictionary>?
        size = UInt32(MemoryLayout.size(ofValue: found))
        guard AudioFileGetProperty(opened, kAudioFilePropertyInfoDictionary, &size, &found) == noErr,
              let values = found?.takeRetainedValue() as? [String: Any] else { return tags }
        func text(_ key: String) -> String? { SoundTags.clean(values[key] as? String) }
        (tags.title, tags.artist, tags.album) = (
            text(kAFInfoDictionary_Title), text(kAFInfoDictionary_Artist), text(kAFInfoDictionary_Album))
        let others = [kAFInfoDictionary_Year, kAFInfoDictionary_Genre, kAFInfoDictionary_Comments, kAFInfoDictionary_Composer,
                      kAFInfoDictionary_Lyricist, kAFInfoDictionary_TrackNumber, kAFInfoDictionary_Copyright,
                      kAFInfoDictionary_RecordedDate]
        if others.contains(where: { text($0) != nil }) { tags.hasMore = true }
        return tags
    }
}
