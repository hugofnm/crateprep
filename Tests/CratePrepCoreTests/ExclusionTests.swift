import Foundation
import Testing
@testable import CratePrepCore

struct ExclusionTests {
    func track(_ id: String, _ title: String, _ artist: String, _ duration: Double = 200) -> Track {
        Track(songID: id, title: title, artist: artist, duration: duration)
    }

    func playlist(_ name: String, _ tracks: [Track]) -> Playlist {
        Playlist(id: name, url: nil, name: name, curator: nil, announcedCount: nil, entries: Playlist.entries(from: tracks))
    }

    func destination(_ name: String) throws -> Destination {
        try #require(Destination(folder: FileManager.default.temporaryDirectory.appendingPathComponent(name)))
    }

    @Test func blacklistReachesEveryPlaylistAndService() {
        let playlists = [playlist("A", [track("1", "Hung Up", "Madonna"), track("2", "Hung Up (SDP Extended Vocal Remix)", "Madonna", 480)]),
                         playlist("B", [track("deezer:9", "Hung up", "Madonna", 202), track("3", "Firework", "Katy Perry")])]
        var finder = ExclusionFinder()
        let result = finder.exclusions(in: playlists, blacklist: [track("1", "Hung Up", "Madonna")], avoidsCopies: false)
        #expect(result == [[.blacklisted, nil], [.blacklisted, nil]])
        #expect(finder.exclusions(in: playlists, blacklist: [], avoidsCopies: false) == [[nil, nil], [nil, nil]])
    }

    @Test func blacklistCanStayInOnePlaylist() {
        var a = playlist("A", [track("1", "Hung Up", "Madonna")]), b = playlist("B", [track("deezer:9", "Hung up", "Madonna", 202)])
        a.blacklist = [track("1", "Hung Up", "Madonna")]
        var finder = ExclusionFinder()
        // Rejected in A, it goes back to B instead of being "already in A".
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[.blacklistedHere], [nil]])
        #expect(finder.exclusions(in: [a, b], blacklist: b.entries.map(\.track), avoidsCopies: true) == [[.blacklisted], [.blacklisted]])
        b.inheritProgress(from: a)
        #expect(b.blacklist?.count == 1)
    }

    @Test func commonTrackBelongsToOnePlaylist() throws {
        let song = track("1", "Rise Up", "Yves Larock"), twin = track("spotify:4", "Rise Up", "Yves Larock", 201)
        var a = playlist("A", [song]), b = playlist("B", [twin, track("5", "Rise Up (Vandalism Remix)", "Yves Larock", 380)])
        var finder = ExclusionFinder()
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[nil], [.elsewhere(playlist: "A"), nil]])
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: false) == [[nil], [nil, nil]])

        // The chosen folder, then the file already filed, prevail over the order.
        b.destination = try destination("b")
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[.elsewhere(playlist: "B")], [nil, nil]])
        a.destination = try destination("a")
        b.entries[0].state = .done(fileName: "x.mp3")
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[.elsewhere(playlist: "B")], [nil, nil]])
        // Already filed on both sides: nothing is touched.
        a.entries[0].state = .done(fileName: "x.mp3")
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[nil], [nil, nil]])
        // Wanted on purpose, or same folder.
        a.entries[0].state = .missing
        a.entries[0].allowsCopy = true
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[nil], [nil, nil]])
        a.entries[0].allowsCopy = nil
        a.destination = b.destination
        #expect(finder.exclusions(in: [a, b], blacklist: [], avoidsCopies: true) == [[nil], [nil, nil]])
    }

    @Test func excludedTrackSettlesItsDoubtAndSurvivesSync() {
        var list = playlist("A", [track("1", "Hello", "Martin Solveig"), track("2", "Hello", "Martin Solveig", 300)])
        list.doubts = [DuplicateDoubt(first: "1", second: "2", reason: "Different duration")]
        #expect(list.heldIDs == ["1", "2"])
        list.entries[0].exclusion = .blacklisted
        list.entries[1].allowsCopy = true
        #expect(list.heldIDs.isEmpty)
        var fresh = playlist("A", list.entries.map(\.track))
        fresh.inheritProgress(from: list)
        #expect(fresh.entries.map(\.exclusion) == [.blacklisted, nil])
        #expect(fresh.entries[1].allowsCopy == true)
    }

    @Test func sharedTracksAcrossManyPlaylists() {
        let words = ["night", "love", "fire", "dance", "rain", "gold", "heart", "sky"]
        let lists = (0..<4).map { p in
            playlist("P\(p)", (0..<150).map { track("\(p)-\($0)", "\(words[$0 % 8]) \(words[$0 / 8 % 8]) \($0)", "Artist \($0 % 90)") })
        }
        var finder = ExclusionFinder()
        let result = finder.exclusions(in: lists, blacklist: Array(lists[0].entries.prefix(50).map(\.track)), avoidsCopies: true)
        #expect(result[3].filter { $0 == .blacklisted }.count == 50)
        #expect(result[3].filter { $0 == .elsewhere(playlist: "P0") }.count == 100)
    }
}

struct ManualSearchTests {
    let track = Track(songID: "1", title: "Let Me Love You (feat. Justin Bieber)", artist: "DJ Snake", duration: 206)

    func peer(_ name: String, _ files: [(String, Int?, Int?)], free: Bool = true) -> SlskdPeerResponse {
        SlskdPeerResponse(username: name, files: files.map {
            SlskdFile(filename: $0.0, size: 8_000_000, bitRate: $0.1, sampleRate: nil, bitDepth: nil, length: $0.2)
        }, hasFreeUploadSlot: free, uploadSpeed: 1000, queueLength: free ? 0 : 12)
    }

    @Test func showsEverythingWithReasons() throws {
        var settings = SoulseekSettings()
        settings.preferredFormats = [.aiff]
        settings.minBitrate = 256
        let hits = SlskdPicker.hits(from: [
            peer("remix", [("music\\Zedd\\1 - Let Me Love You (Zedd remix).flac", nil, 206)]),
            peer("bon", [("music\\DJ Snake\\DJ Snake feat. Justin Bieber - Let Me Love You.flac", nil, 206), ("music\\cover.jpg", nil, nil)]),
            peer("file", [("music\\DJ Snake - Let Me Love You (feat. Justin Bieber).aiff", nil, 206)], free: false),
            peer("mp3", [("a\\DJ Snake - Let Me Love You (feat. Justin Bieber).mp3", 128, 206)]),
            peer("other", [("a\\Madonna - Hung Up.aiff", nil, 206)]),
        ], track: track, preferences: settings)
        #expect(hits.count == 5)
        #expect(hits.prefix(2).map(\.source.username) == ["file", "bon"])
        #expect(hits.prefix(2).allSatisfy { $0.warnings.isEmpty })
        let byUser = Dictionary(uniqueKeysWithValues: hits.map { ($0.source.username, $0) })
        #expect(byUser["bon"]?.source.conversion == .aiff)
        #expect(byUser["bon"]?.folder == "DJ Snake")
        #expect(byUser["remix"]?.warnings.isEmpty == false)
        #expect(byUser["mp3"]?.warnings == ["Unwanted format", "Bitrate too low"])
        #expect(byUser["other"]?.warnings == ["Different title or artist"])
    }

    @Test func sweepKeepsWhatIsAwaited() throws {
        let manager = FileManager.default, root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? manager.removeItem(at: root) }
        let kept = root.appendingPathComponent("été/keep.flac"), old = root.appendingPathComponent("a/b/leftover.flac")
        for url in [kept, old] {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: 100).write(to: url)
        }
        #expect(AudioScanner.sweep(root, olderThan: 120).count == 0)
        #expect(manager.fileExists(atPath: old.path))
        let result = AudioScanner.sweep(root, olderThan: 0, keeping: [kept.path])
        #expect(result.count == 1 && result.bytes == 100)
        #expect(manager.fileExists(atPath: kept.path))
        #expect(!manager.fileExists(atPath: root.appendingPathComponent("a").path))
        #expect(manager.fileExists(atPath: root.path))
    }
}
