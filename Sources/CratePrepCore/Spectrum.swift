import Accelerate
import AVFoundation

/// Repère un MP3 ou un AAC réenregistré en FLAC, AIFF ou WAV : la compression coupe net les aigus, et rien ne les ramène.
public enum SpectrumCheck {
    /// Une chute brutale des aigus.
    public struct Cliff: Sendable, Equatable {
        /// En Hz.
        public var frequency: Double
        /// Écart en décibels entre juste avant et juste après.
        public var drop: Double
    }

    /// Décrit la coupure d'un faux « sans perte », `nil` si rien n'est suspect.
    ///
    /// Mesuré sur de vrais morceaux : un MP3 chute de 30 dB ou plus, à 20,25 kHz au plus ; un original, de 15 dB au plus.
    /// Un AAC à 256 kbps garde tous ses aigus et passe inaperçu.
    public static func fakeLossless(_ url: URL) -> String? {
        guard ["flac", "wav", "aiff", "aif"].contains(url.pathExtension.lowercased()),
              let cliff = (try? cliff(in: url)) ?? nil, cliff.frequency <= 20_250, cliff.drop >= 20 else { return nil }
        let bitrate = cliff.frequency < 17_800 ? "128" : cliff.frequency < 19_100 ? "192" : cliff.frequency < 19_800 ? "256" : "320"
        let kilohertz = (cliff.frequency / 1000).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "fr_FR")))
        return "aigus coupés à \(kilohertz) kHz, comme un MP3 à \(bitrate) kbps"
    }

    private static let size = 8192
    private static let step = 250.0

    /// La plus forte chute au-dessus de 14 kHz, `nil` si le son est trop court ou l'échantillonnage trop bas.
    static func cliff(in url: URL) throws -> Cliff? {
        guard let bands = try bands(of: url), bands.count > 62 else { return nil }
        var best: Cliff?
        // Au-delà, c'est la limite normale d'un CD.
        for i in Int(14_000 / step)..<min(bands.count - 4, 87) {
            let before = bands[(i - 3)..<i].reduce(0, +) / 3, after = bands[(i + 1)...(i + 3)].reduce(0, +) / 3
            if before - after > best?.drop ?? 0 { best = Cliff(frequency: Double(i) * step, drop: before - after) }
        }
        return best
    }

    /// Énergie moyenne par bande de 250 Hz, en décibels, sur des passages répartis dans tout le morceau.
    static func bands(of url: URL) throws -> [Double]? {
        let file = try AVAudioFile(forReading: url), rate = file.processingFormat.sampleRate
        let windows = 240
        guard rate >= 44_100, file.length > AVAudioFramePosition(size * 20),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(size)),
              let transform = try? vDSP.DiscreteFourierTransform(count: size, direction: .forward, transformType: .complexComplex, ofType: Float.self) else { return nil }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        let zeros = [Float](repeating: 0, count: size)
        var spectra: [(energy: Float, power: [Float])] = []
        for index in 0..<windows {
            file.framePosition = (file.length - AVAudioFramePosition(size)) * AVAudioFramePosition(index) / AVAudioFramePosition(windows)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(size))
            guard Int(buffer.frameLength) == size, let channels = buffer.floatChannelData else { continue }
            var mono = Array(UnsafeBufferPointer(start: channels[0], count: size))
            if buffer.format.channelCount > 1 { mono = vDSP.add(mono, Array(UnsafeBufferPointer(start: channels[1], count: size))) }
            let energy = vDSP.meanSquare(mono)
            guard energy > 0 else { continue }
            let output = transform.transform(real: vDSP.multiply(mono, window), imaginary: zeros)
            let half = size / 2, real = Array(output.real[..<half]), imaginary = Array(output.imaginary[..<half])
            spectra.append((energy, vDSP.add(vDSP.square(real), vDSP.square(imaginary))))
        }
        // Les passages calmes n'ont pas d'aigus à comparer.
        spectra.sort { $0.energy > $1.energy }
        let loud = spectra.prefix(max(1, spectra.count / 2))
        guard loud.count >= 10 else { return nil }
        var total = [Float](repeating: 0, count: size / 2)
        for item in loud { total = vDSP.add(total, item.power) }
        let width = rate / Double(size)
        return (0..<Int(rate / 2 / step)).map { band in
            let range = Int(Double(band) * step / width)..<min(size / 2, Int(Double(band + 1) * step / width))
            return 10 * log10(Double(vDSP.mean(total[range])) + 1e-12)
        }
    }
}
