import AVFoundation

extension AudioPreference {
    /// Formats to take failing this one, then to convert. Never from a lossy format to a lossless one.
    public var substitutes: [AudioPreference] {
        switch self {
        case .aiff: [.flac, .wav]
        case .wav: [.flac, .aiff]
        case .flac: [.aiff, .wav]
        case .mp3: AudioConverter.mp3Encoder == nil ? [] : [.aac, .flac, .aiff, .wav]
        case .aac: [.mp3, .flac, .aiff, .wav]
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

/// Maximum quality of lossless files. A file already below it is never inflated.
public enum LosslessQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 16-bit, 44.1 or 48 kHz: read by every player.
    case compatible
    /// 24-bit, 44.1 or 48 kHz.
    case high
    case original

    public var id: String { rawValue }

    var maxBits: Int { self == .compatible ? 16 : self == .high ? 24 : .max }

    /// Stays in the original family (88.2 → 44.1 and 96 → 48): the sound suffers less.
    func rate(for rate: Double) -> Double {
        guard self != .original, rate > 48_000 else { return rate }
        return rate.truncatingRemainder(dividingBy: 44_100) == 0 ? 44_100 : 48_000
    }
}

public struct ConversionRules: Sendable {
    /// Wanted formats; a file in an equivalent format is converted. If empty, the format is kept.
    public var formats: [AudioPreference]
    public var lossless: LosslessQuality
    /// Bitrate of the MP3 and AAC files created, in kbps.
    public var bitrate: Int

    public init(formats: [AudioPreference] = [], lossless: LosslessQuality = .original, bitrate: Int = 320) {
        self.formats = formats
        self.lossless = lossless
        self.bitrate = bitrate
    }
}

public enum AudioConverter {
    /// macOS cannot create MP3 files: this requires `lame` or `ffmpeg`, installed for example with Homebrew.
    public static let mp3Encoder: URL? = ["lame", "ffmpeg"].flatMap { tool in
        ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: "\($0)/\(tool)") }
    }.first { FileManager.default.isExecutableFile(atPath: $0.path) }

    private static let afconvert = URL(fileURLWithPath: "/usr/bin/afconvert")

    /// Format to convert to, or `nil` if the file must be kept as is.
    /// - `isALAC`: a lossless M4A, never to be reduced to MP3.
    static func target(for format: AudioFormat, isALAC: Bool = false, preferences: [AudioPreference]) -> AudioFormat? {
        let current = AudioPreference(format)
        guard !preferences.contains(current) else { return nil }
        if isALAC { return preferences.first { [.aiff, .wav, .flac].contains($0) }?.format }
        return preferences.first { $0.substitutes.contains(current) }?.format
    }

    static func isALAC(_ source: URL) throws -> Bool {
        // No `streamDescription` here: its pointer does not outlive the file, which is released right away.
        try AVAudioFile(forReading: source).fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatAppleLossless
    }

    /// A lossless file heavier than the chosen quality.
    static func exceeds(_ source: URL, _ quality: LosslessQuality) throws -> Bool {
        guard quality != .original else { return false }
        let input = try AVAudioFile(forReading: source)
        let id = input.fileFormat.streamDescription.pointee.mFormatID
        guard id == kAudioFormatLinearPCM || id == kAudioFormatFLAC else { return false }
        let rate = input.fileFormat.sampleRate
        return bits(input) > quality.maxBits || quality.rate(for: rate) != rate
    }

    /// 16, or 24 for anything above.
    private static func bits(_ file: AVAudioFile) -> Int {
        let stream = file.fileFormat.streamDescription.pointee
        return switch stream.mFormatID {
        case kAudioFormatLinearPCM: stream.mBitsPerChannel <= 16 ? 16 : 24
        case kAudioFormatFLAC, kAudioFormatAppleLossless: stream.mFormatFlags == kAppleLosslessFormatFlag_16BitSourceData ? 16 : 24
        default: 16
        }
    }

    /// Creates a temporary file, to be deleted by the caller.
    static func convert(_ source: URL, to format: AudioFormat, rules: ConversionRules = ConversionRules()) throws -> URL {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(format.fileExtension)")
        do {
            switch format {
            case .aiff, .wav: try writePCM(source, to: output, format, rules.lossless)
            case .flac:
                let pcm = try convert(source, to: .aiff, rules: rules)
                defer { try? FileManager.default.removeItem(at: pcm) }
                // The depth is explicit: AVAudioFile always writes 24-bit.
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
            // An interrupted conversion would give a shorter track.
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

    /// AVAudioFile would write AIFC, which some players refuse: `afconvert` creates real AIFF.
    private static func writePCM(_ source: URL, to output: URL, _ format: AudioFormat, _ quality: LosslessQuality) throws {
        let input = try AVAudioFile(forReading: source)
        let rate = input.fileFormat.sampleRate, wantedRate = quality.rate(for: rate)
        let depth = bits(input), wantedDepth = min(depth, quality.maxBits)
        var type = "\(format == .aiff ? "BE" : "LE")I\(wantedDepth)", options: [String] = []
        if wantedRate != rate {
            type += "@\(Int(wantedRate))"
            options += ["--src-quality", "127", "--src-complexity", "bats"]
        }
        // A slight noise replaces the distortion caused by reducing to 16-bit.
        if wantedDepth < depth || (wantedRate != rate && wantedDepth == 16) { options += ["--dither", "1"] }
        try run(afconvert, ["-f", format == .aiff ? "AIFF" : "WAVE", "-d", type] + options + [source.path, output.path])
    }

    private static func encode(_ source: URL, to output: URL, _ settings: [String: Any]) throws {
        let input = try AVAudioFile(forReading: source)
        let base: [String: Any] = [AVSampleRateKey: input.fileFormat.sampleRate, AVNumberOfChannelsKey: input.fileFormat.channelCount]
        // The data is only complete once the file is closed, when leaving this function.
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
