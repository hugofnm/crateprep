import AVFoundation
import Observation

/// Joue un extrait, puis relâche le fichier : la clé reste éjectable.
@MainActor @Observable
final class PreviewPlayer {
    private(set) var playing: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var end: Task<Void, Never>?

    /// Lance l'extrait, ou l'arrête s'il est déjà en cours. `false` si le fichier est illisible.
    func toggle(_ id: String, _ url: URL) -> Bool {
        let wasPlaying = playing == id
        stop()
        if wasPlaying { return true }
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return false }
        // Le début est souvent une intro : l'extrait part du tiers du morceau.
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
