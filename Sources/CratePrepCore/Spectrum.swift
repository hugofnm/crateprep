import Accelerate
import AVFoundation

/// Spots an MP3 or AAC re-recorded as FLAC, AIFF or WAV: compression cuts the treble sharply, and nothing brings it back.
public enum SpectrumCheck {
    /// A sudden drop in the treble.
    public struct Cliff: Sendable, Equatable {
        /// In Hz.
        public var frequency: Double
        /// Gap in decibels between just before and just after.
        public var drop: Double
    }

    /// Describes the cutoff of a fake lossless file, `nil` if nothing is suspicious.
    ///
    /// Measured on real tracks: an MP3 drops by 30 dB or more, at 20.25 kHz at most; an original, by 15 dB at most.
    /// An AAC at 256 kbps keeps all its treble and goes unnoticed.
    public static func fakeLossless(_ url: URL) -> String? {
        guard ["flac", "wav", "aiff", "aif"].contains(url.pathExtension.lowercased()),
              let cliff = (try? cliff(in: url)) ?? nil, cliff.frequency <= 20_250, cliff.drop >= 20 else { return nil }
        let bitrate = cliff.frequency < 17_800 ? "128" : cliff.frequency < 19_100 ? "192" : cliff.frequency < 19_800 ? "256" : "320"
        let kilohertz = (cliff.frequency / 1000).formatted(.number.precision(.fractionLength(0...1)))
        return L("treble cut at \(kilohertz) kHz, like an MP3 at \(bitrate) kbps")
    }

    private static let size = 8192
    private static let step = 250.0

    /// The sharpest drop above 14 kHz, `nil` if the sound is too short or the sample rate too low.
    static func cliff(in url: URL) throws -> Cliff? {
        guard let bands = try bands(of: url), bands.count > 62 else { return nil }
        var best: Cliff?
        // Beyond that, it is the normal limit of a CD.
        for i in Int(14_000 / step)..<min(bands.count - 4, 87) {
            let before = bands[(i - 3)..<i].reduce(0, +) / 3, after = bands[(i + 1)...(i + 3)].reduce(0, +) / 3
            if before - after > best?.drop ?? 0 { best = Cliff(frequency: Double(i) * step, drop: before - after) }
        }
        return best
    }

    /// Average energy per 250 Hz band, in decibels, over passages spread across the whole track.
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
        // Quiet passages have no treble to compare.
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
