import AVFoundation
import Observation

/// Plays a preview, then releases the file: the drive can still be ejected.
@MainActor @Observable
final class PreviewPlayer {
    private(set) var playing: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var end: Task<Void, Never>?

    /// Starts the preview, or stops it if it is already playing. `false` if the file is unreadable.
    func toggle(_ id: String, _ url: URL) -> Bool {
        let wasPlaying = playing == id
        stop()
        if wasPlaying { return true }
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return false }
        // The beginning is often an intro: the preview starts a third of the way into the track.
        if player.duration > 60 { player.currentTime = player.duration / 3 }
        guard player.play() else { return false }
        self.player = player
        playing = id
        end = Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(30, player.duration)))
            if !Task.isCancelled { self?.stop() }
        }
        return true
    }

    func stop() {
        end?.cancel()
        player?.stop()
        player = nil
        playing = nil
    }
}
