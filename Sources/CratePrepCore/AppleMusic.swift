import Foundation

public enum AppleMusicError: LocalizedError, Equatable {
    case invalidLink, privatePlaylist, notFound, unreadable, http(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidLink: "Ce n'est pas un lien de playlist Apple Music."
        case .privatePlaylist: "Cette playlist est privée. Dans Musique, partage-la puis colle le lien de partage."
        case .notFound: "Playlist introuvable. Vérifie qu'elle est bien publique."
        case .unreadable: "La page Apple Music a changé de format, impossible de lire la playlist."
        case .http(let code): "Apple Music a répondu avec une erreur (\(code)). Réessaie dans un instant."
        }
    }
}

public struct PlaylistLink: Equatable, Sendable {
    public let url: URL
    public let id: String
    public let storefront: String

    public init(_ text: String) throws {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("music.apple.com") { text = "https://" + text }
        guard let components = URLComponents(string: text), components.scheme == "https" || components.scheme == "http",
              components.host == "music.apple.com" else { throw AppleMusicError.invalidLink }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.contains("playlist"), let last = parts.last else { throw AppleMusicError.invalidLink }
        if last.hasPrefix("p.") { throw AppleMusicError.privatePlaylist }
        guard last.wholeMatch(of: #/pl\.[A-Za-z0-9-]+/#) != nil else { throw AppleMusicError.invalidLink }
        id = last
        storefront = parts[0].wholeMatch(of: #/[a-z]{2}/#) != nil ? parts[0] : "us"
        url = URL(string: "https://music.apple.com/\(storefront)/playlist/\(last)")!
    }
}

public struct AppleMusicClient: Sendable {
    let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func playlist(_ link: PlaylistLink) async throws -> Playlist {
        var request = URLRequest(url: link.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        // Sans agent de navigateur, Apple peut servir une page sans les données.
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw AppleMusicError.notFound }
        guard status == 200 else { throw AppleMusicError.http(status) }
        var playlist = try Self.parse(html: data, link: link)
        // Les compléments sont facultatifs : sans eux, il manque seulement genre, année et numéro de piste.
        await enrich(&playlist, storefront: link.storefront)
        return playlist
    }

    public static func parse(html: Data, link: PlaylistLink) throws -> Playlist {
        guard let marker = html.range(of: Data(#"id="serialized-server-data">"#.utf8)),
              let end = html.range(of: Data("</script>".utf8), in: marker.upperBound..<html.endIndex),
              let root = try? JSONSerialization.jsonObject(with: html[marker.upperBound..<end.lowerBound]) as? [String: Any],
              let page = ((root["data"] as? [[String: Any]])?.first?["data"]) as? [String: Any],
              let sections = page["sections"] as? [[String: Any]] else { throw AppleMusicError.unreadable }

        func items(_ kind: String) -> [[String: Any]] {
            sections.filter { $0["itemKind"] as? String == kind }.flatMap { $0["items"] as? [[String: Any]] ?? [] }
        }
        guard let header = items("containerDetailHeaderLockup").first else { throw AppleMusicError.notFound }

        var occurrences: [String: Int] = [:]
        let entries: [TrackEntry] = items("trackLockup").compactMap { item in
            let descriptor = item["contentDescriptor"] as? [String: Any]
            guard descriptor?["kind"] as? String == "song",
                  let songID = (descriptor?["identifiers"] as? [String: Any])?["storeAdamID"] as? String,
                  let title = item["title"] as? String else { return nil }
            let artwork = (item["artwork"] as? [String: Any])?["dictionary"] as? [String: Any]
            let artist = item["artistName"] as? String ?? linkTitles(item["subtitleLinks"]).joined(separator: ", ")
            let track = Track(songID: songID, title: clean(title), artist: clean(artist),
                              album: clean(linkTitles(item["tertiaryLinks"]).first ?? ""),
                              duration: (item["duration"] as? Double).map { $0 / 1000 },
                              composer: (item["composer"] as? String).map(clean),
                              artworkTemplate: artwork?["url"] as? String)
            let count = occurrences[songID, default: 0]
            occurrences[songID] = count + 1
            return TrackEntry(id: count == 0 ? songID : "\(songID)#\(count + 1)", track: track)
        }
        guard !entries.isEmpty else { throw AppleMusicError.unreadable }
        let name = clean(header["title"] as? String ?? "")
        return Playlist(id: link.id, url: link.url, name: name.isEmpty ? "Playlist" : name,
                        curator: linkTitles(header["subtitleLinks"]).first.map(clean),
                        announcedCount: header["trackCount"] as? Int, entries: entries)
    }

    private static func linkTitles(_ value: Any?) -> [String] {
        (value as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
    }

    private static func clean(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { ![0x200E, 0x200F, 0x202A, 0x202C, 0xFEFF].contains($0.value) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - iTunes Lookup

    private struct LookupResponse: Decodable { var results: [LookupSong] }
    private struct LookupSong: Decodable {
        var trackId: Int?
        var collectionName: String?
        var collectionArtistName: String?
        var primaryGenreName: String?
        var releaseDate: String?
        var trackNumber: Int?
        var trackCount: Int?
        var discNumber: Int?
        var discCount: Int?
    }

    private func enrich(_ playlist: inout Playlist, storefront: String) async {
        let ids = Array(Set(playlist.entries.map(\.track.songID))).sorted()
        var found: [String: LookupSong] = [:]
        for start in stride(from: 0, to: ids.count, by: 100) {
            let batch = ids[start..<min(start + 100, ids.count)]
            var components = URLComponents(string: "https://itunes.apple.com/lookup")!
            components.queryItems = [.init(name: "id", value: batch.joined(separator: ",")),
                                     .init(name: "country", value: storefront), .init(name: "entity", value: "song")]
            guard let (data, _) = try? await session.data(from: components.url!),
                  let response = try? JSONDecoder().decode(LookupResponse.self, from: data) else { continue }
            for song in response.results { if let id = song.trackId { found[String(id)] = song } }
        }
        for index in playlist.entries.indices {
            guard let song = found[playlist.entries[index].track.songID] else { continue }
            playlist.entries[index].track.genre = song.primaryGenreName
            playlist.entries[index].track.releaseDate = song.releaseDate.map { String($0.prefix(10)) }
            playlist.entries[index].track.albumArtist = song.collectionArtistName
            playlist.entries[index].track.trackNumber = song.trackNumber
            playlist.entries[index].track.trackCount = song.trackCount
            playlist.entries[index].track.discNumber = song.discNumber
            playlist.entries[index].track.discCount = song.discCount
            if playlist.entries[index].track.album.isEmpty {
                playlist.entries[index].track.album = song.collectionName ?? ""
            }
        }
    }
}
