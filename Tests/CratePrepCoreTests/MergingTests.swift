import Foundation
import Testing
@testable import CratePrepCore

@Suite struct ServiceTests {
    @Test func acceptsDeezerAndSpotifyLinks() throws {
        #expect(try PlaylistLink("https://www.deezer.com/fr/playlist/1111141961?utm_source=x").id == "deezer:1111141961")
        #expect(try PlaylistLink("deezer.com/playlist/12").service == .deezer)
        #expect(try PlaylistLink("https://open.spotify.com/intl-fr/playlist/37i9dQZF1DX6J5NfMJS675?si=a").id == "spotify:37i9dQZF1DX6J5NfMJS675")
        #expect(try PlaylistLink("spotify:playlist:37i9dQZF1DX6J5NfMJS675").service == .spotify)
        #expect(PlaylistLink.isShort("https://link.deezer.com/s/abc"))
        #expect(!PlaylistLink.isShort("https://link.deezer.com.evil.test/s/abc"))
    }

    @Test func readsSpotifyPage() throws {
        let link = try PlaylistLink("spotify:playlist:37i9dQZF1DX6J5NfMJS675")
        func page(_ props: String) -> Data { Data("<script id=\"__NEXT_DATA__\" type=\"application/json\">{\"props\":{\"pageProps\":\(props)}}</script>".utf8) }
        let list = try PlaylistClient.parseSpotify(html: page("""
        {"state":{"data":{"entity":{"name":"Techno","subtitle":"Ami","trackList":[
        {"uri":"spotify:track:abc","title":"Nanto","subtitle":"T78,\u{A0}Christian Okrim","duration":264536,"entityType":"track"},
        {"uri":"spotify:episode:x","title":"Podcast","entityType":"episode"}]}}}}
        """), link: link)
        #expect(list.entries.map(\.track.songID) == ["spotify:abc"])
        #expect(list.entries[0].track.artist == "T78, Christian Okrim")
        #expect(list.entries[0].track.duration == 264.536)
        #expect(throws: PlaylistServiceError.notFound(.spotify)) { try PlaylistClient.parseSpotify(html: page("{\"status\":404}"), link: link) }
        #expect(PlaylistClient.spotifyCount(html: Data("<meta name=\"music:song_count\" content=\"150\"/>".utf8)) == 150)
    }
}

@Suite struct MergingTests {
    func track(_ id: String, _ title: String, _ artist: String = "Daft Punk", _ duration: Double? = 200, isrc: String? = nil) -> Track {
        var track = Track(songID: id, title: title, artist: artist, duration: duration)
        track.isrc = isrc
        return track
    }
    func source(_ id: String, _ tracks: [Track]) -> PlaylistSource {
        PlaylistSource(Playlist(id: id, url: URL(string: "https://x.test")!, name: id, curator: nil, announcedCount: nil,
                                entries: Playlist.entries(from: tracks)))!
    }
    func verdict(_ a: Track, _ b: Track) -> String {
        let one = ComparableTrack(a).compare(to: ComparableTrack(b)), two = ComparableTrack(b).compare(to: ComparableTrack(a))
        // Le résultat ne doit pas dépendre de l'ordre des playlists.
        #expect(String("\(one)".prefix(4)) == String("\(two)".prefix(4)))
        return switch one { case .same: "same"; case .doubt: "doubt"; case .different: "different" }
    }

    @Test(arguments: [
        ("One More Time", "Daft Punk", 320.0, "One More Time", "Daft Punk", 321.0, "same"),
        ("Titanium (feat. Sia)", "David Guetta", 245, "Titanium", "David Guetta, Sia", 245, "same"),
        ("Titanium", "David Guetta & Sia", 245, "Titanium (feat. Sia)", "David Guetta", 246, "same"),
        ("Nanto (Original Mix)", "T78", 264, "Nanto", "T78, Christian Okrim", 264, "same"),
        ("Café Del Mar - 2014 Remaster", "Energy 52", 300, "Cafe del Mar", "Energy 52", 302, "same"),
        ("One More Time", "Daft Punk", 320, "One More Time (Short Radio Edit)", "Daft Punk", 235, "doubt"),
        ("Nanto", "T78", 200, "Nanto (Extended Mix)", "T78", 330, "doubt"),
        ("Song (Tiësto Remix)", "X Band", 200, "Song (Tiesto Remix)", "Tiësto", 200, "doubt"),
        ("Song", "X Band", 200, "Song (Tiësto Remix)", "X Band", 330, "different"),
        ("Song (Guetta Remix)", "X Band", 200, "Song (Tiësto Remix)", "X Band", 330, "different"),
        ("Titanium", "David Guetta", 245, "Titanium", "Autre Groupe", 245, "different"),
        ("Hello", "Adele", 245, "Goodbye", "Adele", 245, "different"),
    ]) func comparesTracks(_ t1: String, _ a1: String, _ d1: Double, _ t2: String, _ a2: String, _ d2: Double, _ expected: String) {
        #expect(verdict(track("1", t1, a1, d1), track("deezer:1", t2, a2, d2)) == expected)
    }

    @Test func isrcWins() {
        #expect(verdict(track("1", "A", isrc: "FR1"), track("2", "Tout autre titre", "X", 90, isrc: "fr1")) == "same")
        #expect(verdict(track("1", "Song", "X", nil), track("2", "Song", "X", 90)) == "doubt")
    }

    @Test func mergesSureDuplicatesAndHoldsDoubts() {
        let mine = source("moi", [track("1", "Aerodynamic"), track("2", "One More Time", "Daft Punk", 320), track("2", "One More Time", "Daft Punk", 320)])
        let friend = source("ami", [track("deezer:1", "Aerodynamic"), track("deezer:2", "One More Time (Radio Edit)", "Daft Punk", 235), track("deezer:3", "Voyager")])
        let result = PlaylistMerger.merge([mine, friend], decisions: [])
        #expect(result.entries.map(\.id) == ["1", "2", "deezer:2", "deezer:3"])
        #expect(result.entries[0].members == ["deezer:1"])
        #expect(result.entries[0].sources == ["moi", "ami"])
        #expect(result.doubts.map(\.id) == ["2|deezer:2"])
    }

    @Test func decisionsApply() {
        let a = source("a", [track("1", "Song", "X", 320)]), b = source("b", [track("2", "Song", "X", 200)])
        let both = PlaylistMerger.merge([a, b], decisions: [.init("2", "1", keep: nil)])
        #expect(both.entries.count == 2 && both.doubts.isEmpty)
        let second = PlaylistMerger.merge([a, b], decisions: [.init("1", "2", keep: "2")])
        #expect(second.entries.map(\.id) == ["2"] && second.entries[0].members == ["1"] && second.doubts.isEmpty)
        #expect(second.entries[0].track.duration == 200)
        // Une fusion automatique peut aussi être annulée.
        let c = source("c", [track("3", "Song", "X", 320)])
        #expect(PlaylistMerger.merge([a, c], decisions: []).entries.count == 1)
        #expect(PlaylistMerger.merge([a, c], decisions: [.init("1", "3", keep: nil)]).entries.count == 2)
    }

    @Test func progressSurvivesSync() {
        let a = source("a", [track("1", "Song")]), b = source("b", [track("2", "Song"), track("4", "Autre")])
        var master = Playlist(id: "m", url: nil, name: "M", curator: nil, announcedCount: nil, entries: PlaylistMerger.merge([a, b], decisions: []).entries)
        master.entries[0].state = .done(fileName: "x.mp3")
        let old = master.entries
        // Le morceau quitte la première playlist : son double garde le fichier déjà rangé.
        master.entries = PlaylistMerger.merge([source("a", [track("9", "Neuf")]), b], decisions: []).entries
        master.inheritProgress(from: old)
        #expect(master.entries.map(\.id) == ["9", "2", "4"])
        #expect(master.entries.map(\.state) == [.missing, .done(fileName: "x.mp3"), .missing])
        // Deux morceaux séparés ne se partagent pas le même fichier.
        master.entries = PlaylistMerger.merge([a, b], decisions: [.init("1", "2", keep: nil)]).entries
        master.inheritProgress(from: old)
        #expect(master.entries.map(\.state) == [.done(fileName: "x.mp3"), .missing, .missing])
    }

    @Test func readsPlaylistsSavedBeforeMasters() throws {
        let old = #"{"id":"pl.x","url":"https://music.apple.com/fr/playlist/pl.x","name":"N","entries":[{"id":"1","track":{"songID":"1","title":"t","artist":"a","album":""},"state":{"missing":{}},"rejected":[]}]}"#
        let playlist = try JSONDecoder().decode(Playlist.self, from: Data(old.utf8))
        #expect(!playlist.isMaster && playlist.heldIDs.isEmpty)
    }

    @Test func mergesLargePlaylistsQuickly() {
        // Mots tirés d'une suite fixe, pour des titres variés mais reproductibles.
        func word(_ seed: Int) -> String {
            var value = seed &* 7919 &+ 104_729
            return String((0..<7).map { _ in value = (value &* 48271) % 2_147_483_647; return Character(UnicodeScalar(97 + UInt8(value % 26))) })
        }
        func many(_ p: String) -> PlaylistSource {
            source(p, (0..<500).map { track("\(p)\($0)", "The \(word($0)) \(word($0 / 20 + 9000))", word($0 + 5000), Double(200 + $0)) })
        }
        let start = Date()
        #expect(PlaylistMerger.merge([many("a"), many("b")], decisions: []).entries.count == 500)
        #expect(Date().timeIntervalSince(start) < 20)
        print("fusion 2 x 500 :", Date().timeIntervalSince(start))
    }
}

/// Lecture de vraies playlists : `CRATEPREP_LIVE=1 swift test --filter LiveTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CRATEPREP_LIVE"] != nil)) struct LiveTests {
    @Test(arguments: ["https://www.deezer.com/playlist/1111141961", "https://open.spotify.com/playlist/37i9dQZF1DX4o1oenSJRJd"])
    func reads(_ text: String) async throws {
        let client = PlaylistClient(), start = Date()
        let playlist = try await client.playlist(await client.link(text))
        let tracks = playlist.entries.map(\.track)
        print(playlist.name, tracks.count, "sur", playlist.announcedCount ?? -1, "| pochette", tracks.filter { $0.artworkTemplate != nil }.count,
              "| isrc", tracks.filter { $0.isrc != nil }.count, "| genre", tracks.filter { $0.genre != nil }.count,
              "| date", tracks.filter { $0.releaseDate != nil }.count, "|", Int(Date().timeIntervalSince(start)), "s")
        let again = Date()
        let second = try await client.playlist(await client.link(text), known: tracks)
        print("sync", Int(Date().timeIntervalSince(again)), "s")
        #expect(second.entries.count == playlist.entries.count)
    }
}
