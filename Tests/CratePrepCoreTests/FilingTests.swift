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

/// Tests sur de vrais fichiers audio, créés et relus par ffmpeg (ignorés s'il n'est pas installé).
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
                          "-metadata", "artist=Vieux", "-metadata", "comment=garde-moi"] + codec + [url.path])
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
        // Deux passages : réécrire un fichier déjà traité doit donner le même résultat.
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
        if ["mp3", "flac", "m4a"].contains(ext) { #expect(tags["comment"] == "garde-moi") }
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
        guard ext != "mp3" else { return } // Un MP3 coupé reste lisible : c'est l'écart de durée qui le signale.
        let source = try makeAudio(ext, codec)
        let data = try Data(contentsOf: source)
        try data.prefix(data.count * 6 / 10).write(to: source)
        let target = root.appendingPathComponent("usb")
        await #expect(throws: (any Error).self) { try await Filer().file(source, track: track, into: target, trashOriginal: true) }
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []).isEmpty)
    }

    @Test func neverOverwritesAndFixesWrongExtensions() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let flac = try makeAudio("flac", ["-c:a", "flac"])
        let disguised = root.appendingPathComponent("menteur.mp3")
        try FileManager.default.copyItem(at: flac, to: disguised)
        let target = root.appendingPathComponent("usb")
        let filer = Filer()
        #expect(try await filer.file(disguised, track: track, into: target, trashOriginal: false) == "Beyoncé - Été _ Hiver.flac")
        // Même nom mais contenu différent : les deux sont gardés.
        let other = try makeAudio("flac", ["-c:a", "flac", "-t", "2"], name: "autre")
        #expect(try await filer.file(other, track: track, into: target, trashOriginal: false) == "Beyoncé - Été _ Hiver (2).flac")
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func filingTwiceDoesNotDuplicate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try makeAudio("mp3", ["-c:a", "libmp3lame"])
        let target = root.appendingPathComponent("usb"), filer = Filer()
        let name = try await filer.file(source, track: track, into: target, trashOriginal: false)
        #expect(try await filer.file(source, track: track, into: target, trashOriginal: false) == name)
        #expect(try await filer.file(target.appendingPathComponent(name), track: track, into: target, trashOriginal: true) == name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == [name])
    }

    @Test func survivesUnusualFiles() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let values = TagValues(track: track, jpegArtwork: nil)
        // WAV écrit en flux, sans taille.
        var wav = [UInt8](try Data(contentsOf: makeAudio("wav", ["-c:a", "pcm_s16le"])))
        let position = try #require(Data(wav).range(of: Data("data".utf8))).lowerBound
        wav.replaceSubrange(position + 4..<position + 8, with: [0xFF, 0xFF, 0xFF, 0xFF])
        let output = root.appendingPathComponent("flux.wav")
        try Data(TagWriter.tagged(wav, values: values).bytes).write(to: output)
        try AudioScanner.verifyPlayable(output)
        // M4A dont la boîte « meta » est vide.
        let m4a = MP4.box("ftyp", .code("M4A ") + [0, 0, 0, 0]) + MP4.box("moov", MP4.box("udta", MP4.box("meta", []))) + MP4.box("mdat", [1])
        #expect(try TagWriter.tagged(m4a, values: values).format == .m4a)
        // Identifiant hérité d'iTunes : le BPM qui suit est conservé.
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
        let folder = root.appendingPathComponent("Pas encore/créé")
        let destination = try #require(Destination(folder: folder))
        #expect(destination.resolve()?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
    }
}
