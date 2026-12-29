import Foundation
import Testing
@testable import CratePrepCore

@Suite struct SoulseekTests {
    @Test func decodesSlskdSearch() throws {
        let json = #"""
        {"id":"5f0c","searchText":"a b","state":"Completed, TimedOut","isComplete":true,"responses":[
          {"username":"dj","hasFreeUploadSlot":true,"uploadSpeed":1000,"queueLength":0,"files":[
            {"code":1,"extension":"flac","filename":"Music\\a\\b.flac","size":123,"length":200,"bitDepth":16,"sampleRate":44100}]}]}
        """#
        let search = try JSONDecoder().decode(SlskdSearchResponse.self, from: Data(json.utf8))
        #expect(search.isCompleted)
        let peer = try #require(search.responses?.first)
        #expect(peer.hasFreeUploadSlot == true)
        #expect(peer.files?.first?.fileExtension == "flac")
    }

    @Test func sumsTransferHistory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try TransferTotals(slskdHistory: url) == TransferTotals())
        #expect(TransferTotals().ratio == nil)

        try Data().write(to: url)
        let base = try EncryptedDatabase(url, key: nil)
        _ = try base.rows("CREATE TABLE Transfers (Direction TEXT, Size INTEGER, BytesTransferred INTEGER)")
        // The second download was interrupted.
        _ = try base.rows("INSERT INTO Transfers VALUES ('Download', 3000000000000, 3000000000000), ('Download', 9, 0), ('Upload', 1500000000000, 1500000000000)")
        let totals = try TransferTotals(slskdHistory: url)
        #expect(totals == TransferTotals(downloaded: 3_000_000_000_000, uploaded: 1_500_000_000_000))
        #expect(totals.ratio == 0.5)
    }

    @Test func recognizesRunningSearch() throws {
        let search = try JSONDecoder().decode(SlskdSearchResponse.self, from: Data(#"{"id":"1","state":"InProgress"}"#.utf8))
        #expect(!search.isCompleted)
    }

    /// A save from before these settings must stay readable: otherwise the playlists are lost.
    @Test func readsOlderSettings() throws {
        let json = #"{"enabled":true,"username":"dj","password":"x","preferredFormats":["mp3"],"minBitrate":320,"autoDownload":false}"#
        let settings = try JSONDecoder().decode(SoulseekSettings.self, from: Data(json.utf8))
        #expect(settings.enabled && settings.username == "dj" && settings.minBitrate == 320)
        #expect(settings.maxSearches == 3 && settings.maxDownloads == 3 && settings.cooldown == 5)
        #expect(settings.sharedFolder == nil && !settings.sharesPlaylists)
        let copy = try JSONDecoder().decode(SoulseekSettings.self, from: JSONEncoder().encode(settings))
        #expect(copy == settings)
    }

    /// slskd refuses to start if two shared folders have the same name.
    @Test func namesSharedFoldersOnce() {
        let folders = SharedFolder.list(["/Mac/House", "/Volumes/A/House", "/Volumes/A/House/Sub", "/Volumes/A/House", "/Volumes/B/house", "/Volumes/A/[DJ] Été"])
        #expect(folders.map(\.entry) == ["[House]/Mac/House", "[House 2]/Volumes/A/House", "[house 3]/Volumes/B/house", "/Volumes/A/[DJ] Été"])
        #expect(folders.map { $0.isInside("/Volumes/A") } == [false, true, false, true])
        #expect(!SharedFolder(alias: "x", path: "/Volumes/AB/x").isInside("/Volumes/A"))
    }

    /// With a real slskd offline: CRATEPREP_SLSKD=address,key,configuration,folderA,folderB
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CRATEPREP_SLSKD"] != nil)) func rescansLiveShares() async throws {
        let values = ProcessInfo.processInfo.environment["CRATEPREP_SLSKD"]!.split(separator: ",").map(String.init)
        let connection = SlskdConnection(host: values[0], apiKey: values[1]), client = SlskdClient(), config = URL(fileURLWithPath: values[2])
        let text = try String(contentsOf: config, encoding: .utf8)
        let entries = SharedFolder.list(Array(values[3...])).map { "    - '\($0.entry)'\n" }.joined()
        try text.replacingOccurrences(of: "  directories: []\n", with: "  directories:\n" + entries).write(to: config, atomically: true, encoding: .utf8)
        try await client.rescanShares(afterChange: true, connection: connection)
        try await client.rescanShares(afterChange: false, connection: connection)
        await client.cancelUploads(from: ["House"], connection: connection)
        var request = URLRequest(url: URL(string: values[0] + "/api/v0/shares/contents")!)
        request.setValue(values[1], forHTTPHeaderField: "X-API-Key")
        let body = String(decoding: try await URLSession.shared.data(for: request).0, as: UTF8.self)
        for name in ["a.aiff", "b.aiff", "z.flac"] { #expect(body.contains(name)) }
        #expect(!body.contains("crateprep-1"))
    }

    @Test func gateLimitsAndSpacesLaunches() {
        var gate = LaunchGate()
        let now = Date()
        let results = [
            gate.start(active: 3, limit: 3, cooldown: 5, now: now),
            gate.start(active: 0, limit: 3, cooldown: 5, now: now),
            gate.start(active: 1, limit: 3, cooldown: 5, now: now.addingTimeInterval(4)),
            gate.start(active: 1, limit: 3, cooldown: 5, now: now.addingTimeInterval(5)),
        ]
        #expect(results == [false, true, false, true])
    }

    @Test func simplifiesQueriesButKeepsRemixes() {
        func variants(_ artist: String, _ title: String) -> [String] {
            SoulseekQuery.variants(for: Track(songID: "1", title: title, artist: artist))
        }
        #expect(variants("Alexandra Stan", "Mr. Saxobeat (Radio Edit)")
            == ["Alexandra Stan Mr. Saxobeat Radio Edit", "Alexandra Stan Mr. Saxobeat"])
        #expect(variants("A & B", "Song (feat. C)") == ["A B Song feat. C", "A Song"])
        #expect(variants("X", "Song (Y Remix)") == ["X Song Y Remix"])
        #expect(variants("Jay-Z", "99 Problems") == ["Jay Z 99 Problems"])
    }

    @Test func ranksOneFilePerUser() throws {
        let json = #"""
        [{"username":"a","hasFreeUploadSlot":false,"files":[{"filename":"x.mp3","bitRate":320,"length":200},{"filename":"x.flac","length":200}]},
         {"username":"b","hasFreeUploadSlot":true,"files":[{"filename":"x.flac","length":200},{"filename":"long.flac","length":400}]}]
        """#
        let peers = try JSONDecoder().decode([SlskdPeerResponse].self, from: Data(json.utf8))
        let track = Track(songID: "1", title: "x", artist: "y", duration: 200)
        let ranked = SlskdPicker.ranked(from: peers, track: track, preferences: SoulseekSettings())
        #expect(ranked.map(\.username) == ["b", "a"])
        #expect(ranked.map(\.file.filename) == ["x.flac", "x.flac"])
    }

    @Test func broadensSearchToTitleThenArtist() {
        var track = Track(songID: "1", title: "Song (feat. C)", artist: "A & B", duration: 200)
        #expect(SoulseekQuery.fallbacks(for: track) == ["Song", "A"])
        track.duration = nil
        #expect(SoulseekQuery.fallbacks(for: track).count == 2)
        #expect(SoulseekQuery.fallbacks(for: Track(songID: "1", title: "Justice", artist: "Justice", duration: 200)) == ["Justice"])
    }

    @Test func broadSearchNeedsDurationAndArtistOrAlbum() {
        func kept(_ files: [(String, Int?)], album: String = "Encore") -> [String] {
            let peers = files.enumerated().map { index, file in
                SlskdPeerResponse(username: "u\(index)", files: [SlskdFile(filename: file.0, size: 1, bitRate: 320, length: file.1)])
            }
            let track = Track(songID: "1", title: "Middle", artist: "DJ Snake", album: album, duration: 220)
            return SlskdPicker.ranked(from: peers, track: track, preferences: SoulseekSettings(), broad: true).filter { $0.doubt == nil }.map(\.file.filename)
        }
        // The artist comes before the album alone, even in a less wanted format.
        #expect(kept([(#"m\Encore (2016)\05 Middle.flac"#, 221), (#"m\DJ Snake\Middle.mp3"#, 223), (#"m\dj_snake\Middle.flac"#, 217)])
            == [#"m\dj_snake\Middle.flac"#, #"m\DJ Snake\Middle.mp3"#, #"m\Encore (2016)\05 Middle.flac"#])
        #expect(kept([(#"m\DJ Snake\Middle.flac"#, 224), (#"m\DJ Snake\Middle.flac"#, nil), (#"m\Zedd\Middle.flac"#, 220),
                      (#"m\DJ Snake\Turn Down.flac"#, 220), (#"m\DJ Snake\Middle (Live).flac"#, 220), (#"m\DJ Snake\Middle.ogg"#, 220)]).isEmpty)
        #expect(kept([(#"m\divers\DJ Snake - Middle.flac"#, 220)]).count == 1)
        // The single is named after the track: that is no proof.
        #expect(kept([(#"m\Middle\Middle.flac"#, 220)], album: "Middle - Single").isEmpty)
    }

    @Test func asksWhenABroadSearchIsUnsure() {
        func doubts(_ files: [(String, Int?)], duration: Double? = 220, refused: Set<Int64> = []) -> [String?] {
            let peers = files.enumerated().map { index, file in
                SlskdPeerResponse(username: "u\(index)", files: [SlskdFile(filename: file.0, size: Int64(index), length: file.1)])
            }
            let track = Track(songID: "1", title: "Middle", artist: "DJ Snake", duration: duration)
            return SlskdPicker.ranked(from: peers, track: track, preferences: SoulseekSettings(), broad: true, refused: refused).map(\.doubt)
        }
        let files: [(String, Int?)] = [(#"m\divers\Middle.flac"#, 220), (#"m\DJ Snake\Middle.flac"#, 230), (#"m\DJ Snake\Middle.flac"#, nil), (#"m\DJ Snake\Middle.flac"#, 220)]
        #expect(doubts(files) == [nil, "Unknown duration", "Different duration (3:50 instead of 3:40)", "Artist to confirm"])
        #expect(doubts(files, refused: [2, 3]).count == 2)
        // Without a duration in the playlist, the artist alone is not enough to be sure.
        #expect(doubts([files[3], files[0]], duration: nil) == ["Unknown duration"])
        // Two doubts at once, another version or another title: nothing to offer.
        #expect(doubts([(#"m\divers\Middle.flac"#, 230), (#"m\divers\Middle.flac"#, nil), (#"m\DJ Snake\Middle.flac"#, 260),
                        (#"m\DJ Snake\Middle (Live).flac"#, 220), (#"m\DJ Snake\Turn Down.flac"#, 220)]).isEmpty)
    }

    @Test func explainsRejection() throws {
        let json = #"{"id":"1","username":"k","filename":"a\b.flac","size":10,"state":"Completed, Rejected","bytesTransferred":0,"averageSpeed":0,"exception":"Share at least 10 files","percentComplete":0}"#
        let transfer = try JSONDecoder().decode(SlskdTransfer.self, from: Data(json.utf8))
        #expect(transfer.isCompleted && !transfer.isSucceeded)
        #expect(transfer.failureReason.contains("files must be shared"))
        #expect(SlskdTransfer.known("The wait timed out after 5000 milliseconds (500)") == "the user is not responding")
        #expect(SlskdTransfer.known("Download reported as failed by remote client") == "the user could not send the file")
        #expect(SlskdTransfer.known("Transfer aborted: the remote size of 12 does not match expected size 10") == "the user's file has changed since the search")
        #expect(SlskdTransfer.known("Something else") == nil)
    }

    @Test func fillsShareBuffer() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("mine.txt"))
        #expect(try ShareBuffer.fill(folder, minimum: 12) == 11)
        #expect(try ShareBuffer.fill(folder, minimum: 12) == 0)
        #expect(try ShareBuffer.fill(folder, minimum: 15) == 3)
        let click = folder.appendingPathComponent("Metronome Clicks/Click 60 BPM.wav")
        try AudioScanner.verifyPlayable(click)
    }

    @Test func fallsBackToConvertibleFormats() throws {
        func peer(_ name: String, _ file: String, free: Bool = true, queue: Int = 0) -> String {
            #"{"username":"\#(name)","hasFreeUploadSlot":\#(free),"queueLength":\#(queue),"files":[{"filename":"\#(file)","bitRate":320,"length":200}]}"#
        }
        func users(_ peers: [String], _ formats: [AudioPreference], converts: Bool = true) throws -> [String] {
            var settings = SoulseekSettings()
            settings.preferredFormats = formats
            settings.convertsFormats = converts
            let decoded = try JSONDecoder().decode([SlskdPeerResponse].self, from: Data("[\(peers.joined(separator: ","))]".utf8))
            return SlskdPicker.ranked(from: decoded, track: Track(songID: "1", title: "x", artist: "y", duration: 200), preferences: settings).map(\.username)
        }
        let all = [peer("mp3", "x.mp3"), peer("flac", "x.flac"), peer("aiff", "x.aiff", free: false)]
        #expect(try users(all, [.aiff, .mp3]) == ["aiff", "flac", "mp3"])
        #expect(try users(all, [.aiff, .mp3], converts: false) == ["aiff", "mp3"])
        // A lossless file can become AAC, never the other way round.
        #expect(try users(all, [.aac]) == ["mp3", "flac", "aiff"])
        #expect(try users([peer("mp3", "x.mp3")], [.flac]).isEmpty)
        #expect(try users([peer("loin", "x.aiff", free: false, queue: 300), peer("mp3", "x.mp3")], [.aiff, .mp3]) == ["mp3", "loin"])
    }

    @Test func skipsOtherVersions() {
        func names(_ title: String, _ artist: String, _ files: [String]) -> [String] {
            let peers = files.enumerated().map { SlskdPeerResponse(username: "u\($0)", files: [SlskdFile(filename: "m\\\($1)", size: 1)]) }
            return SlskdPicker.ranked(from: peers, track: Track(songID: "1", title: title, artist: artist), preferences: SoulseekSettings())
                .map(\.file.displayName).sorted()
        }
        #expect(names("Let Me Love You (feat. Justin Bieber)", "DJ Snake",
                      ["1 - Let Me Love You (Zedd remix).flac", "DJ Snake - Let Me Love You (Live).flac", "0104 - Let Me Love You.flac",
                       "dj_snake-let_me_love_you_(feat._justin_bieber)-nbflac.flac"])
            == ["0104 - Let Me Love You.flac", "dj_snake-let_me_love_you_(feat._justin_bieber)-nbflac.flac"])
        #expect(names("Heads Will Roll (A-Trak Remix)", "Yeah Yeah Yeahs", ["01 Heads Will Roll.flac", "01 Heads Will Roll (A-Trak Remix).flac"])
            == ["01 Heads Will Roll (A-Trak Remix).flac"])
        #expect(names("Firework", "Katy Perry", ["FBass.flac", "Katy Perry - Firework (Radio Edit).flac"]) == ["Katy Perry - Firework (Radio Edit).flac"])
        #expect(names("Club Can't Handle Me", "Flo Rida", ["01 - Club Can't Handle Me.flac"]).count == 1)
    }

    @Test func prefersExtendedAndSkipsBlockedUsers() {
        let files = ["DJ Snake - Middle (Extended Mix).flac", "DJ Snake - Middle.flac", "DJ Snake - Middle (Kygo Extended Remix).flac"]
        let peers = files.enumerated().map { SlskdPeerResponse(username: "u\($0)", files: [SlskdFile(filename: "m\\\($1)", size: 1)]) }
        let track = Track(songID: "1", title: "Middle", artist: "DJ Snake")
        func names(_ settings: SoulseekSettings, _ extended: Bool) -> [String] {
            SlskdPicker.ranked(from: peers, track: track, preferences: settings, extended: extended).map(\.file.displayName)
        }
        var settings = SoulseekSettings()
        #expect(names(settings, true) == [files[0]])
        #expect(names(settings, false) == [files[1]])
        settings.blockedUsers = ["u0"]
        #expect(names(settings, true).isEmpty)
        #expect(SlskdPicker.hits(from: peers, track: track, preferences: settings).count == 2)
        #expect(SoulseekQuery.extended(for: track) == "DJ Snake Middle extended")
        #expect(SoulseekQuery.extended(for: track.extended) == nil)
    }

    @Test(arguments: [("Middle", "Middle (Extended Mix)"), ("Mr. Saxobeat (Radio Edit)", "Mr. Saxobeat (Extended Mix)"), ("Titre - Radio Edit", "Titre (Extended Mix)"),
                      ("Heads Will Roll (A-Trak Remix)", "Heads Will Roll (A-Trak Remix) (Extended Mix)"), ("Hey (Extended)", "Hey (Extended)")])
    func namesExtendedVersions(_ title: String, _ expected: String) {
        #expect(Track(songID: "1", title: title, artist: "A").extended.title == expected)
    }

    @Test func abandonedReplacementRestoresTheFiledTrack() {
        var entry = TrackEntry(id: "1", track: Track(songID: "1", title: "Middle", artist: "DJ Snake"))
        entry.state = .ready(path: "/x.flac", origin: .inbox)
        entry.replaces = "DJ Snake - Middle (Extended Mix).aiff"
        entry.withdraw()
        #expect(entry.state == .done(fileName: "DJ Snake - Middle (Extended Mix).aiff"))
        #expect(entry.replaces == nil && entry.isExtended == true && entry.isLossless)
        entry.state = .review(path: "/x.flac", origin: .inbox, reason: "")
        entry.withdraw()
        #expect(entry.state == .missing && entry.isExtended == nil)
    }

    @Test func estimatesSpace() {
        // Measured on a real file: 3 min 34 as 16-bit AIFF weighs 37.9 MB.
        let track = Track(songID: "1", title: "Pompeii", artist: "Bastille", duration: 214)
        let rules = ConversionRules(formats: [.aiff], lossless: .compatible)
        #expect(abs(SpaceEstimate.bytes(for: [track], format: .aiff, rules: rules) - 37_900_000) < 500_000)
        #expect(SpaceEstimate.bytes(for: [track], format: .mp3, rules: rules) < 10_000_000)
        #expect(SpaceEstimate.bytes(for: [track], extended: true, format: .aiff, rules: rules) > 55_000_000)
    }
}
