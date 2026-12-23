import Foundation
import Testing
@testable import CratePrepCore

@Suite struct PlaylistTests {
    @Test func acceptsPlaylistLinks() throws {
        let link = try PlaylistLink("  https://music.apple.com/fr/playlist/ma-soir%C3%A9e/pl.u-BNpVs1GZ4Ld?l=fr ")
        #expect(link.id == "pl.u-BNpVs1GZ4Ld")
        #expect(link.storefront == "fr")
        #expect(try PlaylistLink("music.apple.com/playlist/pl.abc123").storefront == "us")
    }

    @Test(arguments: ["", "bonjour", "https://open.spotify.com/playlist/abc", "https://music.apple.com/fr/album/x/123",
                      "https://music.apple.com.evil.test/fr/playlist/pl.abc"])
    func refusesOtherLinks(_ text: String) {
        #expect(throws: AppleMusicError.invalidLink) { try PlaylistLink(text) }
    }

    @Test func explainsPrivatePlaylists() {
        #expect(throws: AppleMusicError.privatePlaylist) { try PlaylistLink("https://music.apple.com/library/playlist/p.abc") }
    }

    @Test func readsTracksInOrderAndKeepsDuplicates() throws {
        func song(_ id: String, _ title: String) -> String {
            """
            {"title":"\(title)","artistName":"A & B","duration":195105,"composer":"C","contentDescriptor":{"kind":"song","identifiers":{"storeAdamID":"\(id)"}},"tertiaryLinks":[{"title":"Album"}],"artwork":{"dictionary":{"url":"https://x.test/{w}x{h}bb.{f}"}}}
            """
        }
        let json = """
        {"data":[{"data":{"sections":[{"itemKind":"containerDetailHeaderLockup","items":[{"title":"\u{200E}Soirée","trackCount":3,"subtitleLinks":[{"title":"hugo"}]}]},{"itemKind":"trackLockup","items":[\(song("1", "Un")),\(song("2", "Deux")),\(song("1", "Un"))]}]}}]}
        """
        let html = Data("<script type=\"application/json\" id=\"serialized-server-data\">\(json)</script>".utf8)
        let playlist = try AppleMusicClient.parse(html: html, link: PlaylistLink("https://music.apple.com/fr/playlist/pl.x"))
        #expect(playlist.name == "Soirée")
        #expect(playlist.entries.map(\.id) == ["1", "2", "1#2"])
        #expect(playlist.entries[0].track.duration == 195.105)
        #expect(playlist.entries[0].track.artworkURL(size: 800)?.absoluteString == "https://x.test/800x800bb.jpg")
    }

    @Test func namesAreSafeOnFAT32() {
        #expect(FileNaming.fileName(for: Track(songID: "1", title: "What? / \"Why\"...", artist: "AC/DC"), extension: "mp3") == "AC_DC - What_ _ _Why_.mp3")
        #expect(FileNaming.folderName(for: "🪩", id: "pl.u-BNpVs1GZ4Ld") == "Playlist GZ4Ld")
        #expect(FileNaming.folderName(for: "Été 2026 🔥", id: "x") == "Été 2026")
    }
}

@Suite struct MatchingTests {
    let track = Track(songID: "1", title: "Mr. Saxobeat (Radio Edit)", artist: "Alexandra Stan", duration: 195)

    func verdict(_ track: Track, _ candidate: AudioCandidate) -> MatchVerdict? {
        TrackMatcher().match([("k", TrackEntry(id: "1", track: track))], with: [candidate]).first?.verdict
    }
    func isReview(_ verdict: MatchVerdict?) -> Bool { if case .review = verdict { true } else { false } }

    @Test(arguments: ["Alexandra Stan - Mr. Saxobeat.mp3", "01 - Alexandra Stan - Mr Saxobeat (Radio Edit).flac",
                      "03. alexandra_stan - mr_saxobeat.mp3", "Mr Saxobeat - Alexandra Stan.mp3",
                      "Alexandra Stan - Hits - 04 - Mr. Saxobeat.mp3"])
    func recognisesFileNames(_ name: String) {
        let isKnown = verdict(track, AudioCandidate(path: "/d/\(name)", origin: .inbox, duration: 196))
        #expect(isKnown == .certain || (name.contains("Hits") && isReview(isKnown)) )
    }

    @Test func tagsWinOverMeaninglessNames() {
        #expect(verdict(track, AudioCandidate(path: "/d/track07.mp3", origin: .inbox, title: "Mr. Saxobeat", artist: "Alexandra Stan", duration: 194)) == .certain)
    }

    @Test func otherVersionsNeedConfirmation() {
        #expect(isReview(verdict(track, AudioCandidate(path: "/d/Alexandra Stan - Mr. Saxobeat (Extended Mix).mp3", origin: .inbox, duration: 195))))
        #expect(isReview(verdict(track, AudioCandidate(path: "/d/Alexandra Stan - Mr. Saxobeat.mp3", origin: .inbox, duration: 260))))
        #expect(isReview(verdict(track, AudioCandidate(path: "/d/Mr. Saxobeat.mp3", origin: .inbox, duration: 195))))
    }

    @Test func differentRemixersDiffer() {
        let remix = Track(songID: "1", title: "Song (Tiësto Remix)", artist: "X Band", duration: 200)
        #expect(verdict(remix, AudioCandidate(path: "/d/X Band - Song (Tiesto Remix).mp3", origin: .inbox, duration: 200)) == .certain)
        #expect(verdict(remix, AudioCandidate(path: "/d/X Band - Song (Guetta Remix).mp3", origin: .inbox, duration: 200)) != .certain)
    }

    @Test func unrelatedFilesAreIgnored() {
        #expect(verdict(track, AudioCandidate(path: "/d/Ellie Goulding - Lights.mp3", origin: .inbox, duration: 195)) == nil)
        #expect(verdict(track, AudioCandidate(path: "/d/Autre Groupe - Mr. Saxobeat.mp3", origin: .inbox, duration: 195)) != .certain)
    }

    @Test func featuredArtistsDoNotMatter() {
        let track = Track(songID: "1", title: "Titanium (feat. Sia)", artist: "David Guetta", duration: 245)
        #expect(verdict(track, AudioCandidate(path: "/d/x.mp3", origin: .inbox, title: "Titanium", artist: "David Guetta feat. Sia", duration: 245)) == .certain)
    }

    @Test(arguments: [
        ("Gymnopédie No. 1", "Erik Satie", "Erik Satie - Gymnopédie No. 3"),
        ("Another Brick in the Wall, Pt. 1", "Pink Floyd", "Pink Floyd - Another Brick in the Wall, Pt. 2"),
        ("Song (Pt. 1)", "X Band", "X Band - Song (Part II)"),
        ("Titanium", "David Guetta", "David Guetta - Titanium - Karaoke"),
        ("Titanium", "David Guetta", "David Guetta - Titanium - Nicky Romero Bootleg"),
        ("Titanium", "David Guetta", "David Guetta - Titanium (8D Audio)"),
        ("Titanium", "David Guetta", "David Guetta - Titanium (DJ Foo Edit)"),
        ("Titanium", "David Guetta", "Titanium - David Guetta (Instrumental)"),
        ("Under Pressure", "Queen", "Karaoke Queen - Under Pressure"),
        ("Homecoming", "Queen", "Queen Latifah - Homecoming"),
    ]) func lookalikesNeedConfirmation(_ title: String, _ artist: String, _ name: String) {
        let track = Track(songID: "1", title: title, artist: artist, duration: 200)
        #expect(isReview(verdict(track, AudioCandidate(path: "/d/\(name).mp3", origin: .inbox, duration: 200))))
        // Un titre de tag trop simple ne masque pas la mention du nom de fichier.
        if name.contains("Instrumental") {
            #expect(isReview(verdict(track, AudioCandidate(path: "/d/\(name).mp3", origin: .inbox, title: title, artist: artist, duration: 200))))
        }
    }

    @Test(arguments: [
        ("Sweet Dreams (Are Made of This)", "Eurythmics", "Eurythmics - Sweet Dreams Are Made Of This"),
        ("(I Can't Get No) Satisfaction", "The Rolling Stones", "Rolling Stones - I Can't Get No Satisfaction"),
        ("Don't You (Forget About Me)", "Simple Minds", "Simple Minds - Don't You Forget About Me"),
        ("Titanium (feat. Sia)", "David Guetta", "David Guetta-Titanium"),
        ("Titanium (feat. Sia)", "David Guetta", "01-david_guetta-titanium"),
        ("Titanium (feat. Sia)", "David Guetta", "David Guetta — Titanium"),
        ("Titanium (feat. Sia)", "David Guetta", "David Guetta - Titanium (Official Video) 320kbps"),
        ("Titanium (feat. Sia)", "David Guetta", "David Guetta - Titanium | Official Video"),
        ("Titanium (feat. Sia)", "David Guetta", "David Guetta - Titanium Lyrics (1)"),
        ("Live Forever", "Oasis", "Oasis - Live Forever (2014 Remaster)"),
        ("99 Problems", "JAY-Z", "Jay-Z - 99 Problems"),
        ("7 rings", "Ariana Grande", "Ariana Grande - 7 rings"),
        ("Back In Black", "AC/DC", "ACDC - Back in Black"),
    ]) func commonNamesAreRecognised(_ title: String, _ artist: String, _ name: String) {
        let track = Track(songID: "1", title: title, artist: artist, duration: 200)
        #expect(verdict(track, AudioCandidate(path: "/d/\(name).mp3", origin: .inbox, duration: 200)) == .certain)
    }

    @Test func splitsArtistFromTitleTag() {
        let track = Track(songID: "1", title: "Titanium", artist: "David Guetta", duration: 200)
        #expect(verdict(track, AudioCandidate(path: "/d/x9.mp3", origin: .inbox, title: "David Guetta - Titanium (Official Video)",
                                              artist: "DavidGuettaVEVO", duration: 200)) == .certain)
    }

    @Test func bestFileWinsAndIsUsedOnce() {
        let entries = [("a", TrackEntry(id: "1", track: track)), ("b", TrackEntry(id: "2", track: track))]
        let files = [AudioCandidate(path: "/d/Alexandra Stan - Mr. Saxobeat.mp3", origin: .inbox, duration: 195)]
        #expect(TrackMatcher().match(entries.map { (key: $0.0, entry: $0.1) }, with: files).count == 1)
    }

    @Test func rejectedFilesStayRejected() {
        var entry = TrackEntry(id: "1", track: track)
        entry.rejected = ["/d/Alexandra Stan - Mr. Saxobeat.mp3"]
        let file = AudioCandidate(path: "/d/Alexandra Stan - Mr. Saxobeat.mp3", origin: .inbox, duration: 195)
        #expect(TrackMatcher().match([(key: "a", entry: entry)], with: [file]).isEmpty)
    }
}
