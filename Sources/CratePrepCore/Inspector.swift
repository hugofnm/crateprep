import Accelerate
import AVFoundation

/// What is known about a filed file.
public struct FileReport: Codable, Hashable, Sendable {
    /// Another file would make the check obsolete.
    public var fileName: String
    public var isLossless: Bool
    /// Sign of a fake lossless file.
    public var doubt: String?
    public var hasCover: Bool
    public var isDamaged: Bool
    /// Seconds of silence at the start and at the end, `nil` before they are measured.
    public var leadingSilence: Double?
    public var trailingSilence: Double?
    /// The user is fine with it.
    public var isAccepted = false

    /// A fade-out often ends with a few almost silent seconds.
    public var hasLongSilence: Bool { (leadingSilence ?? 0) >= 3 || (trailingSilence ?? 0) >= 6 }
    public var hasProblem: Bool { !isAccepted && (isDamaged || doubt != nil || !hasCover || hasLongSilence) }

    /// The same finding. The wording of `doubt` depends on the language of the app, so it is not compared.
    public func isSameFinding(as other: FileReport) -> Bool {
        (doubt == nil) == (other.doubt == nil) && hasCover == other.hasCover && isDamaged == other.isDamaged && hasLongSilence == other.hasLongSilence
    }
}

public enum FileInspector {
    /// `nil` if the file has disappeared, for example along with the drive.
    public static func inspect(_ url: URL, fileName: String) async -> FileReport? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let hasCover = await hasCover(url, handle)
        try? handle.close()
        var report = FileReport(fileName: fileName, isLossless: false, doubt: nil, hasCover: hasCover, isDamaged: false)
        do {
            // A truncated WAV reads without errors: only the announced size gives it away.
            if isTruncatedWAV(url) { throw TagError.incomplete }
            report.isLossless = try decode(url)
            if report.isLossless { report.doubt = SpectrumCheck.fakeLossless(url) }
            (report.leadingSilence, report.trailingSilence) = try silences(url)
        } catch {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            report.isDamaged = true
        }
        return report
    }

    /// Reads the file and tells whether it is lossless. A compressed format is decoded in full; otherwise, the end is enough.
    private static func decode(_ url: URL) throws -> Bool {
        try AudioScanner.verifyPlayable(url)
        let file = try AVAudioFile(forReading: url), id = file.fileFormat.streamDescription.pointee.mFormatID
        if id == kAudioFormatLinearPCM { return true }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 262_144) else { throw TagError.incomplete }
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { throw TagError.incomplete }
        }
        return id == kAudioFormatFLAC || id == kAudioFormatAppleLossless
    }

    /// Duration below -60 dB at the start and at the end of the file.
    static func silences(_ url: URL) throws -> (leading: Double, trailing: Double) {
        let file = try AVAudioFile(forReading: url), rate = file.processingFormat.sampleRate, limit: Float = 0.001
        // A tenth of a second is precise enough.
        let step = AVAudioFrameCount(rate / 10)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: step) else { throw TagError.incomplete }
        func isSilent() -> Bool {
            guard let channels = buffer.floatChannelData else { return false }
            return (0..<Int(buffer.format.channelCount)).allSatisfy { channel in
                vDSP.maximumMagnitude(UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength))) < limit
            }
        }
        var leading: AVAudioFramePosition = 0
        file.framePosition = 0
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: step)
            guard buffer.frameLength > 0, isSilent() else { break }
            leading = file.framePosition
        }
        if leading >= file.length { return (Double(leading) / rate, 0) }
        // In two-second blocks read forward: going backwards in an MP3 is expensive.
        var end = file.length, trailing: AVAudioFramePosition = 0
        let block = AVAudioFramePosition(rate * 2)
        while end > leading {
            let start = max(leading, end - block)
            file.framePosition = start
            var quietFrom: AVAudioFramePosition? = nil
            while file.framePosition < end {
                let position = file.framePosition
                try file.read(into: buffer, frameCount: min(step, AVAudioFrameCount(end - position)))
                guard buffer.frameLength > 0 else { break }
                if isSilent() { quietFrom = quietFrom ?? position } else { quietFrom = nil }
            }
            guard let quietFrom else { break }
            trailing = file.length - quietFrom
            if quietFrom > start { break }
            end = start
        }
        return (Double(leading) / rate, Double(trailing) / rate)
    }

    private static func isTruncatedWAV(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let end = try? handle.seekToEnd() else { return false }
        defer { try? handle.close() }
        var offset = 0
        func header(_ count: Int) -> [UInt8] {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return [] }
            return (try? handle.read(upToCount: count)).flatMap { $0 }.map(Array.init) ?? []
        }
        let start = header(12)
        guard start.count == 12, start.code(0) == "RIFF" else { return false }
        offset = 12
        while true {
            let chunk = header(8)
            guard chunk.count == 8 else { return false }
            let size = chunk.le32(4)
            if chunk.code(0) == "data" { return size != 0xFFFF_FFFF && offset + 8 + size > Int(end) }
            offset += 8 + size + size % 2
        }
    }

    private static func hasCover(_ url: URL, _ handle: FileHandle) async -> Bool { await picture(url, handle) != nil }

    /// The part of the file that contains the cover: the image is preceded by a few fields there, except in M4A.
    static func picture(_ url: URL, _ handle: FileHandle) async -> Data? {
        func read(_ offset: Int, _ count: Int) -> [UInt8] {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return [] }
            return (try? handle.read(upToCount: count)).flatMap { $0 }.map(Array.init) ?? []
        }
        func picture(in tag: [UInt8]) -> Data? {
            let tag = Data(tag)
            return tag.range(of: Data("APIC".utf8)).map { tag[$0.lowerBound...] }
        }
        let start = read(0, 12)
        guard start.count == 12 else { return nil }
        switch AudioFormat.detect(start + read(12, 4096)) {
        case .aiff, .wav:
            let isLittle = start[0] == 0x52
            var offset = 12
            while true {
                let header = read(offset, 8)
                guard header.count == 8 else { return nil }
                let size = isLittle ? header.le32(4) : header.be32(4)
                if header.code(0).uppercased() == "ID3 " { return picture(in: read(offset + 8, size)) }
                offset += 8 + size + size % 2
            }
        case .flac:
            var offset = ID3.leadingTagLength(start) + 4
            while true {
                let header = read(offset, 4)
                guard header.count == 4 else { return nil }
                if header[0] & 0x7F == 6 { return Data(read(offset + 4, header.be24(1))) }
                if header[0] & 0x80 != 0 { return nil }
                offset += 4 + header.be24(1)
            }
        case .mp3: return picture(in: read(0, ID3.leadingTagLength(start)))
        case .m4a, nil:
            let items = (try? await AVURLAsset(url: url).load(.commonMetadata)) ?? []
            guard let item = items.first(where: { $0.commonKey == .commonKeyArtwork }) else { return nil }
            return (try? await item.load(.dataValue)) ?? Data()
        }
    }
}
