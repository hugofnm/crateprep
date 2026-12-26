import AVFoundation

extension AudioPreference {
    /// Formats à prendre à défaut de celui-ci, puis à convertir. Jamais d'un format avec perte vers un format sans perte.
    public var substitutes: [AudioPreference] {
        switch self {
        case .aiff: [.flac, .wav]
        case .wav: [.flac, .aiff]
        case .flac: [.aiff, .wav]
        case .mp3: AudioConverter.mp3Encoder == nil ? [] : [.aac]
        case .aac: [.mp3]
        }
    }

    init(_ format: AudioFormat) {
        self = switch format {
        case .mp3: .mp3
        case .flac: .flac
        case .m4a: .aac
        case .aiff: .aiff
        case .wav: .wav
        }
    }

    var format: AudioFormat {
        switch self {
        case .mp3: .mp3
        case .flac: .flac
        case .aac: .m4a
        case .aiff: .aiff
        case .wav: .wav
        }
    }
}

/// Qualité maximale des fichiers sans perte. Un fichier déjà en dessous n'est jamais gonflé.
public enum LosslessQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 16 bits, 44,1 ou 48 kHz : lu par toutes les platines.
    case compatible
    /// 24 bits, 44,1 ou 48 kHz.
    case high
    case original

    public var id: String { rawValue }

    var maxBits: Int { self == .compatible ? 16 : self == .high ? 24 : .max }

    /// Reste dans la famille d'origine (88,2 → 44,1 et 96 → 48) : le son en souffre moins.
    func rate(for rate: Double) -> Double {
        guard self != .original, rate > 48_000 else { return rate }
        return rate.truncatingRemainder(dividingBy: 44_100) == 0 ? 44_100 : 48_000
    }
}

public struct ConversionRules: Sendable {
    /// Formats voulus ; un fichier d'un format équivalent est converti. Vide, le format est gardé.
    public var formats: [AudioPreference]
    public var lossless: LosslessQuality
    /// Débit des MP3 et AAC créés, en kbps.
    public var bitrate: Int

    public init(formats: [AudioPreference] = [], lossless: LosslessQuality = .original, bitrate: Int = 320) {
        self.formats = formats
        self.lossless = lossless
        self.bitrate = bitrate
    }
}

public enum AudioConverter {
    /// macOS ne sait pas créer de MP3 : il faut `lame` ou `ffmpeg`, installés par exemple avec Homebrew.
    public static let mp3Encoder: URL? = ["lame", "ffmpeg"].flatMap { tool in
        ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: "\($0)/\(tool)") }
    }.first { FileManager.default.isExecutableFile(atPath: $0.path) }

    private static let afconvert = URL(fileURLWithPath: "/usr/bin/afconvert")

    /// Format vers lequel convertir, ou `nil` s'il faut garder le fichier tel quel.
    /// - `isALAC` : un M4A sans perte, à ne jamais réduire en MP3.
    static func target(for format: AudioFormat, isALAC: Bool = false, preferences: [AudioPreference]) -> AudioFormat? {
        let current = AudioPreference(format)
        guard !preferences.contains(current) else { return nil }
        if isALAC { return preferences.first { [.aiff, .wav, .flac].contains($0) }?.format }
        return preferences.first { $0.substitutes.contains(current) }?.format
    }

    static func isALAC(_ source: URL) throws -> Bool {
        // Pas de `streamDescription` ici : son pointeur ne survit pas au fichier, libéré aussitôt.
        try AVAudioFile(forReading: source).fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatAppleLossless
    }

    /// Un fichier sans perte plus lourd que la qualité choisie.
    static func exceeds(_ source: URL, _ quality: LosslessQuality) throws -> Bool {
        guard quality != .original else { return false }
        let input = try AVAudioFile(forReading: source)
        let id = input.fileFormat.streamDescription.pointee.mFormatID
        guard id == kAudioFormatLinearPCM || id == kAudioFormatFLAC else { return false }
        let rate = input.fileFormat.sampleRate
        return bits(input) > quality.maxBits || quality.rate(for: rate) != rate
    }

    /// 16, ou 24 pour tout ce qui dépasse.
    private static func bits(_ file: AVAudioFile) -> Int {
        let stream = file.fileFormat.streamDescription.pointee
        return switch stream.mFormatID {
        case kAudioFormatLinearPCM: stream.mBitsPerChannel <= 16 ? 16 : 24
        case kAudioFormatFLAC, kAudioFormatAppleLossless: stream.mFormatFlags == kAppleLosslessFormatFlag_16BitSourceData ? 16 : 24
        default: 16
        }
    }

    /// Crée un fichier temporaire, à effacer par l'appelant.
    static func convert(_ source: URL, to format: AudioFormat, rules: ConversionRules = ConversionRules()) throws -> URL {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(format.fileExtension)")
        do {
            switch format {
            case .aiff, .wav: try writePCM(source, to: output, format, rules.lossless)
            case .flac:
                let pcm = try convert(source, to: .aiff, rules: rules)
                defer { try? FileManager.default.removeItem(at: pcm) }
                // La profondeur est explicite : AVAudioFile écrit toujours en 24 bits.
                let flag = try bits(AVAudioFile(forReading: pcm)) == 16 ? 1 : 3
                try run(afconvert, ["-f", "flac", "-d", "flac/\(flag)", pcm.path, output.path])
            case .m4a:
                let channels = Int(try AVAudioFile(forReading: source).fileFormat.channelCount)
                try encode(source, to: output, [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: rules.bitrate * 1000 * min(channels, 2) / 2,
                                                AVEncoderAudioQualityKey: AVAudioQuality.max.rawValue])
            case .mp3:
                let wav = try convert(source, to: .wav, rules: ConversionRules(lossless: .compatible))
                defer { try? FileManager.default.removeItem(at: wav) }
                try encodeMP3(wav, to: output, bitrate: rules.bitrate)
            }
            // Une conversion interrompue donnerait un morceau plus court.
            let before = try duration(source), after = try duration(output)
            guard abs(before - after) < 0.5 else { throw FilingError.conversionFailed }
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error is FilingError ? error : FilingError.conversionFailed
        }
    }

    private static func duration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// AVAudioFile écrirait de l'AIFC, que des platines refusent : `afconvert` crée du vrai AIFF.
    private static func writePCM(_ source: URL, to output: URL, _ format: AudioFormat, _ quality: LosslessQuality) throws {
        let input = try AVAudioFile(forReading: source)
        let rate = input.fileFormat.sampleRate, wantedRate = quality.rate(for: rate)
        let depth = bits(input), wantedDepth = min(depth, quality.maxBits)
        var type = "\(format == .aiff ? "BE" : "LE")I\(wantedDepth)", options: [String] = []
        if wantedRate != rate {
            type += "@\(Int(wantedRate))"
            options += ["--src-quality", "127", "--src-complexity", "bats"]
        }
        // Un léger bruit remplace la distorsion due à la réduction à 16 bits.
        if wantedDepth < depth || (wantedRate != rate && wantedDepth == 16) { options += ["--dither", "1"] }
        try run(afconvert, ["-f", format == .aiff ? "AIFF" : "WAVE", "-d", type] + options + [source.path, output.path])
    }

    private static func encode(_ source: URL, to output: URL, _ settings: [String: Any]) throws {
        let input = try AVAudioFile(forReading: source)
        let base: [String: Any] = [AVSampleRateKey: input.fileFormat.sampleRate, AVNumberOfChannelsKey: input.fileFormat.channelCount]
        // Les données ne sont complètes qu'à la fermeture du fichier, à la sortie de cette fonction.
        let file = try AVAudioFile(forWriting: output, settings: base.merging(settings) { $1 })
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 65_536) else { throw FilingError.conversionFailed }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try file.write(from: buffer)
        }
    }

    private static func encodeMP3(_ wav: URL, to output: URL, bitrate: Int) throws {
        guard let tool = mp3Encoder else { throw FilingError.conversionFailed }
        try run(tool, tool.lastPathComponent == "lame"
            ? ["--quiet", "-h", "-b", "\(bitrate)", wav.path, output.path]
            : ["-v", "error", "-y", "-i", wav.path, "-c:a", "libmp3lame", "-b:a", "\(bitrate)k", output.path])
    }

    private static func run(_ tool: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FilingError.conversionFailed }
    }
}
