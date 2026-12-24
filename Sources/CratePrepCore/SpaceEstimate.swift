import Foundation

/// Place que prendront des morceaux une fois rangés.
public enum SpaceEstimate {
    /// Octets par seconde. Une moyenne pour le FLAC, dont la taille dépend du morceau.
    static func rate(_ format: AudioPreference, _ rules: ConversionRules) -> Double {
        // La plupart des morceaux sont à 44,1 kHz ; la qualité d'origine dépasse rarement 24 bits.
        let pcm = 44_100.0 * 2 * (rules.lossless == .compatible ? 2 : 3)
        return switch format {
        case .aiff, .wav: pcm
        case .flac: pcm * 0.7
        case .mp3, .aac: Double(rules.bitrate) * 1000 / 8
        }
    }

    public static func bytes(for tracks: [Track], extended: Bool = false, format: AudioPreference, rules: ConversionRules) -> Int64 {
        let seconds = tracks.reduce(0.0) { sum, track in
            sum + (track.duration ?? 240) * (extended && !Track.isExtended(track.title) ? 1.6 : 1)
        }
        // Les tags et la jaquette pèsent environ 200 ko.
        return Int64(seconds * rate(format, rules)) + Int64(tracks.count) * 200_000
    }
}
