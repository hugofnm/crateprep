import Foundation

public enum MusicService: String, Sendable {
    case apple, deezer, spotify

    public var label: String {
        switch self {
        case .apple: "Apple Music"
        case .deezer: "Deezer"
        case .spotify: "Spotify"
        }
    }

    public init?(host: String?) {
        switch host {
        case "music.apple.com": self = .apple
        case "deezer.com", "www.deezer.com": self = .deezer
        case "open.spotify.com": self = .spotify
        default: return nil
        }
    }
}

public enum PlaylistServiceError: LocalizedError, Equatable {
    case notFound(MusicService), unreadable(MusicService), http(MusicService, Int), shortLink

    public var errorDescription: String? {
        switch self {
        case .notFound(let service): "Playlist \(service.label) introuvable. Vérifie qu'elle est bien publique."
        case .unreadable(let service): "\(service.label) a changé de format, impossible de lire la playlist."
        case .http(let service, let code): "\(service.label) a répondu avec une erreur (\(code)). Réessaie dans un instant."
        case .shortLink: "Ce lien court ne mène pas à une playlist. Ouvre-le dans ton navigateur et copie l'adresse complète."
        }
    }
}

public struct PlaylistLink: Equatable, Sendable {
    public let service: MusicService
    public let url: URL
    public let id: String
    public let storefront: String

    public init(_ text: String) throws {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("spotify:playlist:") { text = "https://open.spotify.com/playlist/" + text.dropFirst(17) }
        if !text.contains("://") { text = "https://" + text }
        guard let components = URLComponents(string: text), components.scheme == "https" || components.scheme == "http",
              let service = MusicService(host: components.host) else { throw AppleMusicError.invalidLink }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.contains("playlist"), let last = parts.last else { throw AppleMusicError.invalidLink }
        self.service = service
        switch service {
        case .apple:
            if last.hasPrefix("p.") { throw AppleMusicError.privatePlaylist }
            guard last.wholeMatch(of: #/pl\.[A-Za-z0-9-]+/#) != nil else { throw AppleMusicError.invalidLink }
            id = last
            storefront = parts[0].wholeMatch(of: #/[a-z]{2}/#) != nil ? parts[0] : "us"
            url = URL(string: "https://music.apple.com/\(storefront)/playlist/\(last)")!
        case .deezer:
            guard last.wholeMatch(of: #/[0-9]+/#) != nil else { throw AppleMusicError.invalidLink }
            id = "deezer:\(last)"
            storefront = ""
            url = URL(string: "https://www.deezer.com/playlist/\(last)")!
        case .spotify:
            guard last.wholeMatch(of: #/[A-Za-z0-9]{22}/#) != nil else { throw AppleMusicError.invalidLink }
            id = "spotify:\(last)"
            storefront = ""
            url = URL(string: "https://open.spotify.com/playlist/\(last)")!
        }
    }

    /// Lien court des boutons « Partager » de Deezer et Spotify : il faut le suivre pour connaître la playlist.
    public static func isShort(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = URLComponents(string: text.contains("://") ? text : "https://" + text)?.host
        return ["link.deezer.com", "deezer.page.link", "spotify.link"].contains(host ?? "")
    }
}

/// Lit une playlist publique, quel que soit son service.
public struct PlaylistClient: Sendable {
    let session: URLSession
    let deezer: DeezerClient

    public init(session: URLSession = .shared) {
        self.session = session
        deezer = DeezerClient(session: session)
    }

    public func link(_ text: String) async throws -> PlaylistLink {
        guard PlaylistLink.isShort(text) else { return try PlaylistLink(text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed) else { throw AppleMusicError.invalidLink }
        components.scheme = "https"
        let (_, response) = try await session.data(for: Self.request(components.url!))
        guard let final = response.url, let link = try? PlaylistLink(final.absoluteString) else { throw PlaylistServiceError.shortLink }
        return link
    }

    /// `known` évite de redemander les informations des morceaux déjà importés.
    public func playlist(_ link: PlaylistLink, known: [Track] = []) async throws -> Playlist {
        let previous = known
        let known = Dictionary(known.map { ($0.songID, $0) }, uniquingKeysWith: { a, _ in a })
        switch link.service {
        case .apple: return try await AppleMusicClient(session: session).playlist(link)
        case .deezer:
            var playlist = try await deezer.playlist(link)
            playlist.entries = Playlist.entries(from: await deezer.addAlbums(to: playlist.entries.map(\.track), known: known))
            return playlist
        case .spotify:
            var playlist = try await spotifyPlaylist(link)
            // La page publique ne donne ni album, ni pochette, ni ISRC : Deezer les complète quand il reconnaît le morceau.
            let found = await deezer.identify(playlist.entries.map(\.track), known: known)
            var tracks = await deezer.addAlbums(to: found, known: known)
            // Au-delà de 100 titres, un morceau absent de la page n'est pas forcément retiré : on garde ceux déjà vus.
            if let total = playlist.announcedCount, total > tracks.count {
                let current = Set(tracks.map(\.songID))
                tracks += previous.filter { !current.contains($0.songID) }.prefix(total - tracks.count)
            }
            playlist.entries = Playlist.entries(from: tracks)
            return playlist
        }
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: - Spotify

    private func spotifyPlaylist(_ link: PlaylistLink) async throws -> Playlist {
        let id = link.id.dropFirst("spotify:".count)
        async let page = try? session.data(for: Self.request(link.url)).0
        let (data, response) = try await session.data(for: Self.request(URL(string: "https://open.spotify.com/embed/playlist/\(id)")!))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw PlaylistServiceError.notFound(.spotify) }
        guard status == 200 else { throw PlaylistServiceError.http(.spotify, status) }
        var playlist = try Self.parseSpotify(html: data, link: link)
        playlist.announcedCount = await page.flatMap(Self.spotifyCount)
        return playlist
    }

    /// Nombre réel de titres, donné par la page complète.
    static func spotifyCount(html: Data) -> Int? {
        String(decoding: html, as: UTF8.self).firstMatch(of: #/music:song_count" content="(\d+)"/#).flatMap { Int($0.1) }
    }

    public static func parseSpotify(html: Data, link: PlaylistLink) throws -> Playlist {
        guard let marker = html.range(of: Data(#"id="__NEXT_DATA__""#.utf8)),
              let start = html.range(of: Data(">".utf8), in: marker.upperBound..<html.endIndex),
              let end = html.range(of: Data("</script>".utf8), in: start.upperBound..<html.endIndex),
              let root = try? JSONSerialization.jsonObject(with: html[start.upperBound..<end.lowerBound]) as? [String: Any],
              let props = (root["props"] as? [String: Any])?["pageProps"] as? [String: Any] else { throw PlaylistServiceError.unreadable(.spotify) }
        // Une playlist privée ou supprimée répond 200, avec l'erreur dans la page.
        if props["status"] as? Int == 404 { throw PlaylistServiceError.notFound(.spotify) }
        guard let data = (props["state"] as? [String: Any])?["data"] as? [String: Any], let entity = data["entity"] as? [String: Any],
              let list = entity["trackList"] as? [[String: Any]] else { throw PlaylistServiceError.unreadable(.spotify) }
        let tracks: [Track] = list.compactMap { item in
            guard item["entityType"] as? String == "track", let uri = item["uri"] as? String, uri.hasPrefix("spotify:track:"),
                  let title = item["title"] as? String else { return nil }
            let artist = (item["subtitle"] as? String ?? "").replacingOccurrences(of: "\u{A0}", with: " ")
            return Track(songID: "spotify:\(uri.dropFirst(14))", title: AppleMusicClient.clean(title), artist: AppleMusicClient.clean(artist),
                         duration: (item["duration"] as? Double).map { $0 / 1000 })
        }
        guard !tracks.isEmpty else { throw PlaylistServiceError.notFound(.spotify) }
        let name = AppleMusicClient.clean(entity["name"] as? String ?? "")
        return Playlist(id: link.id, url: link.url, name: name.isEmpty ? "Playlist" : name, curator: entity["subtitle"] as? String,
                        announcedCount: nil, entries: Playlist.entries(from: tracks))
    }
}

/// API publique de Deezer, limitée à 50 requêtes par tranche de 5 secondes.
public actor DeezerClient {
    private let session: URLSession
    private var recent: [Date] = []

    public init(session: URLSession = .shared) { self.session = session }

    struct Named: Decodable { var name: String }
    struct AlbumRef: Decodable { var id: Int?; var title: String?; var cover_xl: String? }
    struct Song: Decodable {
        var id: Int
        var title: String
        var duration: Double?
        var isrc: String?
        var artist: Named?
        var album: AlbumRef?
    }
    struct Songs: Decodable { var data: [Song]; var total: Int? }
    struct Header: Decodable { var title: String; var nb_tracks: Int?; var creator: Named? }
    struct Genres: Decodable { var data: [Named] }
    struct Album: Decodable { var release_date: String?; var nb_tracks: Int?; var genres: Genres?; var artist: Named? }
    private struct Failure: Decodable {
        struct Detail: Decodable { var code: Int? }
        var error: Detail
    }

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        var components = URLComponents(string: "https://api.deezer.com/\(path)")!
        if !query.isEmpty { components.queryItems = query }
        for attempt in 0..<3 {
            try await waitForSlot()
            let (data, response) = try await session.data(for: PlaylistClient.request(components.url!))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw PlaylistServiceError.http(.deezer, status) }
            // Les erreurs arrivent avec un code 200 ; la 4 signale trop de requêtes.
            if let failure = try? JSONDecoder().decode(Failure.self, from: data) {
                guard failure.error.code == 4, attempt < 2 else { throw PlaylistServiceError.notFound(.deezer) }
                try await Task.sleep(for: .seconds(5))
                continue
            }
            do { return try JSONDecoder().decode(T.self, from: data) } catch { throw PlaylistServiceError.unreadable(.deezer) }
        }
        throw PlaylistServiceError.http(.deezer, 429)
    }

    private func waitForSlot() async throws {
        while true {
            recent.removeAll { $0.timeIntervalSinceNow < -5 }
            if recent.count < 45 { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        recent.append(Date())
    }

    static func track(_ song: Song) -> Track {
        var track = Track(songID: "deezer:\(song.id)", title: AppleMusicClient.clean(song.title), artist: AppleMusicClient.clean(song.artist?.name ?? ""),
                          album: AppleMusicClient.clean(song.album?.title ?? ""), duration: song.duration,
                          artworkTemplate: song.album?.cover_xl?.replacingOccurrences(of: "1000x1000", with: "{w}x{h}"))
        track.isrc = song.isrc
        track.deezerAlbumID = song.album?.id
        return track
    }

    func playlist(_ link: PlaylistLink) async throws -> Playlist {
        let id = link.id.dropFirst("deezer:".count)
        let header: Header = try await get("playlist/\(id)")
        var songs: [Song] = [], offset = 0
        while true {
            let page: Songs = try await get("playlist/\(id)/tracks", [.init(name: "index", value: "\(offset)"), .init(name: "limit", value: "500")])
            songs += page.data
            offset += 500
            if page.data.isEmpty || offset >= page.total ?? 0 { break }
        }
        guard !songs.isEmpty else { throw PlaylistServiceError.notFound(.deezer) }
        return Playlist(id: link.id, url: link.url, name: AppleMusicClient.clean(header.title), curator: header.creator?.name,
                        announcedCount: header.nb_tracks, entries: Playlist.entries(from: songs.map(Self.track)))
    }

    private func map<Key: Hashable & Sendable, Value: Sendable>(_ keys: [Key], _ body: @escaping @Sendable (Key) async -> Value?) async -> [Key: Value] {
        await withTaskGroup(of: (Key, Value?).self) { group in
            var result: [Key: Value] = [:], next = keys.makeIterator()
            for _ in 0..<8 { if let key = next.next() { group.addTask { (key, await body(key)) } } }
            while let (key, value) = await group.next() {
                result[key] = value
                if let key = next.next() { group.addTask { (key, await body(key)) } }
            }
            return result
        }
    }

    /// Complète genre, date et artiste de l'album. Facultatif : un échec laisse le morceau tel quel.
    func addAlbums(to tracks: [Track], known: [String: Track]) async -> [Track] {
        var result = tracks
        for index in tracks.indices {
            if let old = known[tracks[index].songID], old.releaseDate != nil { result[index] = old }
        }
        let wanted = Set(result.filter { $0.releaseDate == nil }.compactMap(\.deezerAlbumID))
        let albums = await map(Array(wanted)) { id in try? await self.get("album/\(id)") as Album }
        for index in result.indices {
            guard result[index].releaseDate == nil, let id = result[index].deezerAlbumID, let album = albums[id] else { continue }
            result[index].releaseDate = album.release_date.flatMap { $0.hasPrefix("0000") ? nil : $0 }
            result[index].trackCount = album.nb_tracks
            result[index].albumArtist = album.artist?.name
            result[index].genre = album.genres?.data.first?.name
        }
        return result
    }

    /// Retrouve sur Deezer des morceaux venus d'ailleurs, sans jamais accepter un doute.
    func identify(_ tracks: [Track], known: [String: Track]) async -> [Track] {
        let wanted = tracks.filter { known[$0.songID]?.artworkTemplate == nil }
        let found: [Track: Track] = await map(Array(Set(wanted))) { track in
            let artist = TrackMatcher.artists(track.artist).first ?? track.artist
            guard let songs: Songs = try? await self.get("search", [.init(name: "q", value: "\(artist) \(track.title)"), .init(name: "limit", value: "10")])
            else { return nil }
            let target = ComparableTrack(track)
            return songs.data.map(Self.track).first { ComparableTrack($0).compare(to: target) == .same }
        }
        return tracks.map { track in
            if let old = known[track.songID], old.artworkTemplate != nil { return old }
            guard let match = found[track] else { return track }
            var result = track
            result.complete(with: match)
            result.deezerAlbumID = match.deezerAlbumID
            return result
        }
    }
}
