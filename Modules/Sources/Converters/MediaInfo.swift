import AVFoundation
import Foundation
import Observability

/// What the headers of a movie or sound say.
struct MediaInfo {
    /// Tracks stop working when their asset is gone.
    let asset: AVURLAsset
    let seconds: Double
    let videoTrack: AVAssetTrack?
    let audioTrack: AVAssetTrack?
    let trackCount: Int
    let audioFormat: AudioStreamBasicDescription?
    let channelLayout: Data?
    let isProtected: Bool
    let metadata: [AVMetadataItem]
    let hasLocation: Bool
    let hasDetails: Bool
    /// Upright, in whole pixels.
    let size: CGSize
    let framesPerSecond: Double
    let videoBitRate: Double
    let audioBitRate: Double
    let isHEVC: Bool
    let videoRange: CMTimeRange
    let audioRange: CMTimeRange
    let transform: CGAffineTransform
    var hasVideo: Bool { videoTrack != nil }
    var hasAudio: Bool { audioTrack != nil }

    init(_ asset: AVURLAsset, failure: ErrorCode) async throws {
        do {
            let (tracks, duration, isProtected, metadata) = try await asset.load(
                .tracks, .duration, .hasProtectedContent, .metadata)
            guard duration.isNumeric, duration.seconds > 0 else { throw CodedError(failure) }
            self.asset = asset
            seconds = duration.seconds
            trackCount = tracks.count
            // The restriction on references does not hold for timelines made from this asset, so it is checked here.
            for track in tracks {
                guard try await track.load(.isSelfContained) else { throw CodedError(.inputExternalReference) }
            }
            let video = tracks.first { $0.mediaType == .video }
            let audio = tracks.first { $0.mediaType == .audio }
            (videoTrack, audioTrack) = (video, audio)
            guard video != nil || audio != nil else { throw CodedError(failure) }

            let description = try await audio?.load(.formatDescriptions).first
            audioFormat = description?.audioStreamBasicDescription
            // No recorder is faster. Far above it the mixer of the system ends the process.
            if let rate = audioFormat?.mSampleRate, !(1...768_000).contains(rate) { throw CodedError(failure) }
            var length = 0
            channelLayout = description.flatMap { description in
                CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &length).map { Data(bytes: $0, count: length) }
            }
            audioBitRate = Double(try await audio?.load(.estimatedDataRate) ?? 0)
            audioRange = try await audio?.load(.timeRange) ?? .zero

            if let video {
                let (natural, transform, rate, bits, descriptions, range) = try await video.load(
                    .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .formatDescriptions, .timeRange)
                let upright = CGRect(origin: .zero, size: natural).applying(transform)
                guard upright.width.isFinite, upright.height.isFinite, upright.width >= 1, upright.height >= 1
                else { throw CodedError(failure) }
                size = CGSize(width: upright.width.rounded(), height: upright.height.rounded())
                self.transform = transform
                framesPerSecond = rate.isFinite && rate > 0 ? Double(min(max(rate, 0.01), 1_000)) : 30
                videoBitRate = Double(bits)
                isHEVC = descriptions.contains { $0.mediaSubType == .hevc }
                videoRange = range
            } else {
                (size, transform, framesPerSecond, videoBitRate, isHEVC, videoRange) = (.zero, .identity, 0, 0, false, .zero)
            }
            self.isProtected = isProtected
            self.metadata = metadata
            hasLocation = metadata.contains(where: MediaMetadata.isLocation)
            hasDetails = metadata.contains {
                [.commonKeyTitle, .commonKeyArtist, .commonKeyAlbumName, .commonKeyArtwork, .commonKeyCreationDate,
                 .commonKeyModel].contains($0.commonKey)
            }
        } catch is CancellationError { throw CancellationError() } catch let error as CodedError { throw error } catch {
            throw CodedError(failure)
        }
    }
}
