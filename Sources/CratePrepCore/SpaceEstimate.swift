import Foundation

/// Space that tracks will take once filed.
public enum SpaceEstimate {
    /// Bytes per second. An average for FLAC, whose size depends on the track.
    static func rate(_ format: AudioPreference, _ rules: ConversionRules) -> Double {
        // Most tracks are at 44.1 kHz; the original quality rarely exceeds 24-bit.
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
        // Tags and cover weigh about 200 KB.
        return Int64(seconds * rate(format, rules)) + Int64(tracks.count) * 200_000
    }
}
