import AppKit
import AVFoundation
import Observation
import SwiftUI
import ToolPlan

/// Plays the source of a tool window. Created only after the service has read and accepted the file.
/// This is the one place where the app itself decodes a file, see T24 in docs/threat-model.md.
@MainActor
@Observable
final class MediaPlayer {
    private(set) var time = 0.0
    private(set) var isPlaying = false
    @ObservationIgnored let player: AVPlayer
    let seconds: Double
    /// Playing stops at its end.
    @ObservationIgnored var range: TimeSpan
    @ObservationIgnored var speed = 1.0
    /// Silent here, so that a redaction can be heard before it is saved.
    @ObservationIgnored var silences: [TimeSpan] = []
    @ObservationIgnored private var clock: Task<Void, Never>?

    init(_ url: URL, seconds: Double) {
        self.seconds = seconds
        range = TimeSpan(start: 0, end: seconds)
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause
    }

    func toggle() { if isPlaying { pause() } else { play() } }

    func play() {
        if time >= range.end - 0.05 || time < range.start { seek(to: range.start) }
        isPlaying = true
        player.isMuted = isSilent
        player.playImmediately(atRate: Float(speed))
        clock?.cancel()
        // An observer of the player would have to be removed by hand. This ends with the window.
        clock = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                guard let self, tick() else { return }
            }
        }
    }

    func pause() {
        clock?.cancel()
        player.pause()
        isPlaying = false
    }

    func seek(to seconds: Double) {
        time = min(max(0, seconds), self.seconds)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 90_000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private var isSilent: Bool { silences.contains { time >= $0.start && time < $0.end } }

    /// False when playing is over.
    private func tick() -> Bool {
        let now = player.currentTime().seconds
        if now.isFinite { time = min(max(0, now), seconds) }
        player.isMuted = isSilent
        guard time < range.end, player.timeControlStatus != .paused else {
            pause()
            return false
        }
        return true
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    final class Surface: NSView {
        let playerLayer = AVPlayerLayer()

        init(_ player: AVPlayer) {
            super.init(frame: .zero)
            playerLayer.player = player
            layer = playerLayer
            wantsLayer = true
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }
    }

    func makeNSView(context: Context) -> Surface { Surface(player) }
    func updateNSView(_ view: Surface, context: Context) {}
}
