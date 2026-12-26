import Foundation
import Testing
@testable import CratePrepCore

private let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.fileExists(atPath: $0) }

@discardableResult
private func run(_ tool: String, _ arguments: [String]) throws -> String {
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return String(decoding: data, as: UTF8.self)
}

/// Tests on real audio files, created and read back by ffmpeg (skipped if it is not installed).
@Suite(.enabled(if: ffmpeg != nil)) struct FilingTests {
    let root: URL
    let track: Track

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CratePrepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var track = Track(songID: "1", title: "Été / Hiver", artist: "Beyoncé", album: "L'album", duration: 3, composer: "Quelqu'un")
        track.genre = "Variété"
        track.releaseDate = "2011-05-06"
        track.trackNumber = 3
        track.trackCount = 12
        self.track = track
    }

    static let formats: [(String, [String])] = [
        ("mp3", ["-c:a", "libmp3lame", "-id3v2_version", "3"]), ("mp3", ["-c:a", "libmp3lame", "-id3v2_version", "4"]),
        ("flac", ["-c:a", "flac"]), ("m4a", ["-c:a", "aac"]), ("m4a", ["-c:a", "aac", "-movflags", "+faststart"]),
        ("m4a", ["-c:a", "alac", "-movflags", "+faststart"]), ("aiff", ["-c:a", "pcm_s16be", "-write_id3v2", "1"]), ("wav", ["-c:a", "pcm_s24le"]),
    ]

    func makeAudio(_ ext: String, _ codec: [String], name: String = "source") throws -> URL {
        let url = root.appendingPathComponent("\(name).\(ext)")
        try run(ffmpeg!, ["-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=3", "-metadata", "title=Ancien",
                          "-metadata", "artist=Old", "-metadata", "comment=keep-me"] + codec + [url.path])
        return url
    }

    func audioHash(_ url: URL) throws -> String { try run(ffmpeg!, ["-i", url.path, "-map", "0:a", "-f", "md5", "-"]) }

    @Test(arguments: formats.indices) func writesTagsWithoutTouchingTheSound(_ index: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (ext, codec) = Self.formats[index]
        let source = try makeAudio(ext, codec)
        let cover = root.appendingPathComponent("cover.jpg")
        try run(ffmpeg!, ["-y", "-f", "lavfi", "-i", "color=red:s=320x320", "-frames:v", "1", cover.path])
        let values = TagValues(track: track, jpegArtwork: [UInt8](try Data(contentsOf: cover)))
        var bytes = [UInt8](try Data(contentsOf: source))
        // Two passes: rewriting a file already processed must give the same result.
        for _ in 0..<2 { bytes = try TagWriter.tagged(bytes, values: values).bytes }
        let output = root.appendingPathComponent("out.\(ext)")
        try Data(bytes).write(to: output)

        #expect(try audioHash(source) == audioHash(output))
        try AudioScanner.verifyPlayable(output)
        let probe = try run(ffmpeg!.replacingOccurrences(of: "ffmpeg", with: "ffprobe"),
                            ["-v", "error", "-show_format", "-show_streams", "-of", "json", output.path])
        let json = try #require(try JSONSerialization.jsonObject(with: Data(probe.utf8)) as? [String: Any])
        let raw = (json["format"] as? [String: Any])?["tags"] as? [String: String] ?? [:]
        let tags = Dictionary(raw.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        #expect(tags["title"] == "Été / Hiver")
        #expect(tags["artist"] == "Beyoncé")
        #expect(tags["album"] == "L'album")
        #expect(tags["genre"] == "Variété")
        #expect(tags["composer"] == "Quelqu'un")
        #expect(tags["date"]?.hasPrefix("2011") == true)
        #expect(tags["track"]?.hasPrefix("3") == true)
        if ["mp3", "flac", "m4a"].contains(ext) { #expect(tags["comment"] == "keep-me") }
        let streams = json["streams"] as? [[String: Any]] ?? []
        #expect(streams.contains { $0["codec_name"] as? String == "mjpeg" && $0["width"] as? Int == 320 })

        let read = await AudioScanner.read(output, origin: .inbox)
        #expect(read.title == "Été / Hiver")
        #expect(read.artist == "Beyoncé")
        #expect(abs((read.duration ?? 0) - 3) < 0.2)
    }

    @Test(arguments: [0, 2, 3, 4, 6, 7]) func refusesTruncatedFiles(_ index: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (ext, codec) = Self.formats[index]
        guard ext != "mp3" else { return } // A truncated MP3 remains readable: the duration gap is what reveals it.
        let source = try makeAudio(ext, codec)
        let data = try Data(contentsOf: source)
        try data.prefix(data.count * 6 / 10).write(to: source)
        let target = root.appendingPathComponent("usb")
        await #expect(throws: (any Error).self) { try await Filer(findsCovers: false).file(source, track: track, into: target, trashOriginal: true) }
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []).isEmpty)
    }

    @Test func neverOverwritesAndFixesWrongExtensions() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let flac = try makeAudio("flac", ["-c:a", "flac"])
        let disguised = root.appendingPathComponent("menteur.mp3")
        try FileManager.default.copyItem(at: flac, to: disguised)
        let target = root.appendingPathComponent("usb")
        let filer = Filer(findsCovers: false)
        #expect(try await filer.file(disguised, track: track, into: target, trashOriginal: false) == "Beyoncé - Été _ Hiver.flac")
        // Same name but different content: both are kept.
        let other = try makeAudio("flac", ["-c:a", "flac", "-t", "2"], name: "other")
        #expect(try await filer.file(other, track: track, into: target, trashOriginal: false) == "Beyoncé - Été _ Hiver (2).flac")
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func filingTwiceDoesNotDuplicate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try makeAudio("mp3", ["-c:a", "libmp3lame"])
        let target = root.appendingPathComponent("usb"), filer = Filer(findsCovers: false)
        let name = try await filer.file(source, track: track, into: target, trashOriginal: false)
        #expect(try await filer.file(source, track: track, into: target, trashOriginal: false) == name)
        #expect(try await filer.file(target.appendingPathComponent(name), track: track, into: target, trashOriginal: true) == name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == [name])
    }

    @Test func survivesUnusualFiles() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let values = TagValues(track: track, jpegArtwork: nil)
        // WAV written as a stream, without a size.
        var wav = [UInt8](try Data(contentsOf: makeAudio("wav", ["-c:a", "pcm_s16le"])))
        let position = try #require(Data(wav).range(of: Data("data".utf8))).lowerBound
        wav.replaceSubrange(position + 4..<position + 8, with: [0xFF, 0xFF, 0xFF, 0xFF])
        let output = root.appendingPathComponent("flux.wav")
        try Data(TagWriter.tagged(wav, values: values).bytes).write(to: output)
        try AudioScanner.verifyPlayable(output)
        // M4A whose "meta" box is empty.
        let m4a = MP4.box("ftyp", .code("M4A ") + [0, 0, 0, 0]) + MP4.box("moov", MP4.box("udta", MP4.box("meta", []))) + MP4.box("mdat", [1])
        #expect(try TagWriter.tagged(m4a, values: values).format == .m4a)
        // Identifier inherited from iTunes: the BPM that follows is kept.
        let frames = [UInt8].code("TS2 ") + .be32(2) + [0, 0, 0, 65] + .code("TBPM") + .be32(4) + [0, 0, 0] + .code("128")
        let tag = [UInt8].code("ID3") + [3, 0, 0] + .syncsafe(frames.count) + frames
        #expect(ID3.parse(tag).map(\.id) == ["TBPM"])
    }

    @Test func scannerSkipsPartialDownloads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try makeAudio("mp3", ["-c:a", "libmp3lame"])
        try FileManager.default.copyItem(at: source, to: root.appendingPathComponent("a.mp3.part"))
        try FileManager.default.copyItem(at: source, to: root.appendingPathComponent(".cache.mp3"))
        #expect(AudioScanner.files(in: root).count == 1)
        let result = await AudioIndex().candidates(in: [root], origin: .inbox, settled: 60)
        #expect(result.ready.isEmpty && result.pending)
    }

    @Test func destinationSurvivesRoundTrip() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Not yet/créé")
        let destination = try #require(Destination(folder: folder))
        #expect(destination.resolve()?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
    }

    /// Without loss, the sound must be bit-for-bit identical after conversion.
    @Test(arguments: [("flac", "s16", AudioFormat.aiff), ("flac", "s32", .aiff), ("flac", "s16", .wav), ("aiff", "", .flac), ("wav", "", .aiff)])
    func convertsLosslessly(_ ext: String, _ depth: String, _ target: AudioFormat) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let codec = switch ext {
        case "flac": ["-c:a", "flac", "-sample_fmt", depth, "-ar", "48000", "-ac", "2"]
        case "aiff": ["-c:a", "pcm_s24be"]
        default: ["-c:a", "pcm_s16le"]
        }
        let source = try makeAudio(ext, codec)
        let output = try AudioConverter.convert(source, to: target)
        defer { try? FileManager.default.removeItem(at: output) }
        #expect(AudioFormat.detect([UInt8](try Data(contentsOf: output))) == target)
        if target == .aiff { #expect([UInt8](try Data(contentsOf: output)).code(8) == "AIFF") }
        func hash(_ url: URL) throws -> String { try run(ffmpeg!, ["-i", url.path, "-map", "0:a", "-c:a", "pcm_s32le", "-f", "md5", "-"]) }
        #expect(try hash(source) == hash(output))
    }

    @Test(arguments: [("mp3", ["-c:a", "libmp3lame"], AudioFormat.m4a), ("m4a", ["-c:a", "aac"], .mp3)])
    func convertsBetweenLossyFormats(_ ext: String, _ codec: [String], _ target: AudioFormat) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        guard target != .mp3 || AudioConverter.mp3Encoder != nil else { return }
        let output = try AudioConverter.convert(try makeAudio(ext, codec), to: target)
        defer { try? FileManager.default.removeItem(at: output) }
        #expect(AudioFormat.detect([UInt8](try Data(contentsOf: output))) == target)
    }

    @Test func convertsWhenFilingAndRebuilds() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var offline = track
        offline.artworkTemplate = nil
        let flac = try makeAudio("flac", ["-c:a", "flac"]), usb = root.appendingPathComponent("usb"), filer = Filer(findsCovers: false)
        let name = try await filer.file(flac, track: track, into: usb, trashOriginal: false, rules: ConversionRules(formats: [.aiff, .mp3]))
        #expect(name == "Beyoncé - Été _ Hiver.aiff")
        let again = try await filer.file(usb.appendingPathComponent(name), track: offline, into: usb, trashOriginal: false,
                                         rules: ConversionRules(formats: [.aiff]), replacing: usb.appendingPathComponent(name))
        #expect(again == name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: usb.path) == [name])
        // A wanted format is never converted, nor a lossy format to a lossless one.
        #expect(AudioConverter.target(for: .mp3, preferences: [.aiff, .mp3]) == nil)
        #expect(AudioConverter.target(for: .mp3, preferences: [.aiff]) == nil)
    }

    /// An ALAC is lossless: it becomes AIFF, never MP3.
    @Test func convertsALACWithoutLoss() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let alac = try makeAudio("m4a", ["-c:a", "alac"]), usb = root.appendingPathComponent("usb"), filer = Filer(findsCovers: false)
        let hash = try audioHash(alac)
        let name = try await filer.file(alac, track: track, into: usb, trashOriginal: false, rules: ConversionRules(formats: [.mp3, .aiff]))
        #expect(name == "Beyoncé - Été _ Hiver.aiff")
        #expect(try audioHash(usb.appendingPathComponent(name)) == hash)
        #expect(AudioConverter.target(for: .m4a, isALAC: true, preferences: [.mp3]) == nil)
    }

    @Test func normalizesCovers() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, size) in [("a.png", "1200x1200"), ("b.jpg", "300x300")] {
            let url = root.appendingPathComponent(name)
            try run(ffmpeg!, ["-y", "-f", "lavfi", "-i", "color=red:s=\(size)", "-frames:v", "1", url.path])
            let jpeg = try #require(CoverImage.normalized(try Data(contentsOf: url)))
            #expect(TagWriter.jpegSize(jpeg).width == (name == "a.png" ? 640 : 300))
            #expect(Data(jpeg).range(of: Data("Exif".utf8)) == nil)
            #expect(Data(jpeg).range(of: Data([0xFF, 0xC2])) == nil)
        }
    }

    /// 96 kHz and 24-bit reduced to what every player reads; a file that is already light stays intact.
    @Test(arguments: [("aiff", 96_000, 48_000), ("wav", 88_200, 44_100), ("flac", 96_000, 48_000)])
    func lightensHeavyFiles(_ ext: String, _ rate: Int, _ expected: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let heavyCodec = ["aiff": ["-c:a", "pcm_s24be"], "wav": ["-c:a", "pcm_s24le"], "flac": ["-c:a", "flac", "-sample_fmt", "s32"]][ext]!
        let heavy = try makeAudio(ext, heavyCodec + ["-ar", "\(rate)", "-ac", "2"])
        let rules = ConversionRules(lossless: .compatible), usb = root.appendingPathComponent("usb"), filer = Filer(findsCovers: false)
        let name = try await filer.file(heavy, track: track, into: usb, trashOriginal: false, rules: rules)
        let output = usb.appendingPathComponent(name)
        #expect(output.pathExtension == ext)
        let probe = try run(ffmpeg!.replacingOccurrences(of: "ffmpeg", with: "ffprobe"),
                            ["-v", "error", "-select_streams", "a", "-show_entries", "stream=sample_rate,sample_fmt", "-of", "csv=p=0", output.path])
        #expect(probe.contains("s16,\(expected)"))
        #expect(try !AudioConverter.exceeds(output, .compatible))
        let bytes = [UInt8](try Data(contentsOf: output))
        if ext == "aiff" { #expect(bytes.code(8) == "AIFF") }
        // Ordinary PCM, not "extensible".
        if ext == "wav" { #expect(bytes.code(12) == "fmt " && bytes[16] == 16 && bytes[20] == 1 && bytes[21] == 0) }
    }

    @Test func spotsInflatedMP3() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        guard AudioConverter.mp3Encoder != nil else { return }
        // White noise fills the whole spectrum, like a very dense track.
        let noise = root.appendingPathComponent("bruit.wav"), genuine = root.appendingPathComponent("vrai.flac")
        _ = try run(ffmpeg!, ["-v", "error", "-y", "-f", "lavfi", "-i", "anoisesrc=d=12:r=44100:a=0.3", "-ac", "2", noise.path])
        _ = try run(ffmpeg!, ["-v", "error", "-y", "-i", noise.path, genuine.path])
        #expect(SpectrumCheck.fakeLossless(genuine) == nil)
        for bitrate in [128, 320] {
            let mp3 = root.appendingPathComponent("\(bitrate).mp3"), fake = root.appendingPathComponent("\(bitrate).flac")
            _ = try run(ffmpeg!, ["-v", "error", "-y", "-i", noise.path, "-c:a", "libmp3lame", "-b:a", "\(bitrate)k", mp3.path])
            _ = try run(ffmpeg!, ["-v", "error", "-y", "-i", mp3.path, "-ar", "48000", fake.path])
            #expect(SpectrumCheck.fakeLossless(fake)?.contains("\(bitrate) kbps") == true)
            // A real MP3 has nothing to hide.
            #expect(SpectrumCheck.fakeLossless(mp3) == nil)
        }
    }

    @Test func replacesAFiledFileAndInspectsIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let usb = root.appendingPathComponent("usb"), filer = Filer(findsCovers: false)
        let old = try await filer.file(makeAudio("mp3", ["-c:a", "libmp3lame"], name: "a"), track: track, into: usb, trashOriginal: false)
        let new = try await filer.file(makeAudio("flac", ["-c:a", "flac"], name: "b"), track: track, into: usb, trashOriginal: false,
                                       replacing: usb.appendingPathComponent(old))
        #expect(try FileManager.default.contentsOfDirectory(atPath: usb.path) == [new])
        let report = try #require(await FileInspector.inspect(usb.appendingPathComponent(new), fileName: new))
        #expect(report.isLossless && !report.hasCover && !report.isDamaged && report.hasProblem)
    }

    @Test(arguments: formats.indices) func inspectsEveryFormat(_ index: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (ext, codec) = Self.formats[index]
        let source = try makeAudio(ext, codec), cover = root.appendingPathComponent("cover.jpg")
        try run(ffmpeg!, ["-y", "-f", "lavfi", "-i", "color=red:s=320x320", "-frames:v", "1", cover.path])
        for hasCover in [false, true] {
            let values = TagValues(track: track, jpegArtwork: hasCover ? [UInt8](try Data(contentsOf: cover)) : nil)
            let bytes = try TagWriter.tagged([UInt8](try Data(contentsOf: source)), values: values).bytes
            let output = root.appendingPathComponent("out.\(ext)")
            try Data(bytes).write(to: output)
            var report = await FileInspector.inspect(output, fileName: "x")
            #expect(report?.isDamaged == false && report?.hasCover == hasCover)
            #expect(report?.isLossless == !["libmp3lame", "aac"].contains(codec[1]))
            // Cut off along the way.
            try Data(bytes.prefix(bytes.count * 6 / 10)).write(to: output)
            report = await FileInspector.inspect(output, fileName: "x")
            #expect(ext == "mp3" || report?.isDamaged == true)
        }
        #expect(await FileInspector.inspect(root.appendingPathComponent("absent.mp3"), fileName: "x") == nil)
    }

    @Test func undoesAReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        final class Box: @unchecked Sendable { var url: URL? }
        let usb = root.appendingPathComponent("usb"), filer = Filer(findsCovers: false), box = Box()
        let old = try await filer.file(makeAudio("flac", ["-c:a", "flac"], name: "a"), track: track, into: usb, trashOriginal: false)
        let hash = try audioHash(usb.appendingPathComponent(old))
        let second = root.appendingPathComponent("b.flac")
        try run(ffmpeg!, ["-y", "-f", "lavfi", "-i", "sine=frequency=880:duration=3", second.path])
        let new = try await filer.file(second, track: track, into: usb, trashOriginal: false, replacing: usb.appendingPathComponent(old)) { _ in } trashed: { box.url = $0 }
        #expect(try audioHash(usb.appendingPathComponent(new)) != hash)
        let trashed = try #require(box.url)
        try await filer.restore(trashed, as: old, replacing: new, in: usb)
        #expect(try audioHash(usb.appendingPathComponent(old)) == hash)
        #expect(try FileManager.default.contentsOfDirectory(atPath: usb.path) == [old])
        // The Trash no longer contains the old file: a second undo breaks nothing.
        await #expect(throws: FilingError.self) { try await filer.restore(trashed, as: old, replacing: new, in: usb) }
        #expect(try audioHash(usb.appendingPathComponent(old)) == hash)
    }

    @Test(arguments: [("flac", ["-c:a", "flac"]), ("mp3", ["-c:a", "libmp3lame"]), ("m4a", ["-c:a", "aac"])])
    func measuresSilences(_ ext: String, _ codec: [String]) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("silence.\(ext)")
        // 4 s of silence, 3 s of sound, 7.5 s of silence.
        try run(ffmpeg!, ["-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=3", "-af", "adelay=4000:all=1,apad=pad_dur=7.5"] + codec + [url.path])
        let found = try FileInspector.silences(url)
        #expect(abs(found.leading - 4) < 0.3 && abs(found.trailing - 7.5) < 0.3)
        let plain = try FileInspector.silences(makeAudio(ext, codec))
        #expect(plain.leading < 0.3 && plain.trailing < 0.3)
    }

    @Test func namesAKeyForFAT32() {
        #expect(KeyDisk.label("Clé de Hugo été 2026") == "CLE DE HUGO")
        #expect(KeyDisk.label("été/été") == "ETE ETE")
        #expect(KeyDisk.label("🎧🎧").isEmpty)
        #expect(KeyDisk.label("--rf /") == "RF")
    }

    /// Read-only: this test never calls the erasing.
    @Test func systemDiskIsNotErasable() {
        #expect(KeyDisk(volume: URL(fileURLWithPath: "/"))?.isErasable != true)
    }

    @Test func measuresWhatFillsAKey() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, size) in [("COM/a.mp3", 100_000), ("COM/SOUS/b.mp3", 200_000), ("Divers/c.flac", 300_000), ("PIONEER/export.pdb", 50_000), (".Trashes/501/d.mp3", 40_000)] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: file)
        }
        let folder = { (path: String) in root.appendingPathComponent(path, isDirectory: true) }
        let usage = try #require(KeyUsage(volume: root, folders: [("com", "COM", folder("COM")), ("sous", "SOUS", folder("COM/SOUS"))]))
        func bytes(_ kind: KeyUsage.Part.Kind) -> Int64 { usage.parts.first { $0.kind == kind }?.bytes ?? 0 }
        #expect((100_000..<120_000).contains(bytes(.playlist("com"))))
        #expect((200_000..<220_000).contains(bytes(.playlist("sous"))))
        #expect((300_000..<320_000).contains(bytes(.otherMusic)))
        #expect((50_000..<70_000).contains(bytes(.rekordbox)))
        #expect((40_000..<60_000).contains(bytes(.trash)))
    }
}
