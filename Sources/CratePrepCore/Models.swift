import Foundation

public struct Track: Codable, Hashable, Sendable {
    public var songID: String
    public var title: String
    public var artist: String
    public var album: String
    public var duration: Double?
    public var composer: String?
    public var artworkTemplate: String?
    // Compléments fournis par l'API iTunes Lookup.
    public var genre: String?
    public var releaseDate: String?
    public var albumArtist: String?
    public var trackNumber: Int?
    public var trackCount: Int?
    public var discNumber: Int?
    public var discCount: Int?

    public init(songID: String, title: String, artist: String, album: String = "", duration: Double? = nil,
                composer: String? = nil, artworkTemplate: String? = nil) {
        self.songID = songID
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.composer = composer
        self.artworkTemplate = artworkTemplate
    }

    public func artworkURL(size: Int) -> URL? {
        guard let artworkTemplate else { return nil }
        let string = artworkTemplate
            .replacingOccurrences(of: "{w}", with: "\(size)")
            .replacingOccurrences(of: "{h}", with: "\(size)")
            .replacingOccurrences(of: "{f}", with: "jpg")
        guard let url = URL(string: string), url.scheme == "https" else { return nil }
        return url
    }
}

/// D'où vient un fichier : ceux du dossier surveillé sont déplacés, les autres sont seulement copiés.
public enum FileOrigin: String, Codable, Sendable {
    case inbox, library
}

public enum TrackState: Codable, Hashable, Sendable {
    case missing
    /// Correspondance incertaine : l'utilisateur tranche.
    case review(path: String, origin: FileOrigin, reason: String)
    /// Fichier trouvé, en attente du dossier de destination.
    case ready(path: String, origin: FileOrigin)
    case processing(path: String, origin: FileOrigin)
    /// Nom du fichier, relatif au dossier de la playlist.
    case done(fileName: String)
    case failed(path: String, origin: FileOrigin, message: String)
}

public struct TrackEntry: Codable, Identifiable, Hashable, Sendable {
    /// Identifiant stable d'une ligne : un même morceau peut figurer deux fois dans la playlist.
    public var id: String
    public var track: Track
    public var state: TrackState = .missing
    public var rejected: Set<String> = []

    public init(id: String, track: Track) {
        self.id = id
        self.track = track
    }
}

public struct Playlist: Codable, Identifiable, Sendable {
    public var id: String
    public var url: URL
    public var name: String
    public var curator: String?
    /// Nombre de morceaux annoncé par Apple Music, parfois supérieur à ce que la page publique contient.
    public var announcedCount: Int?
    public var entries: [TrackEntry]
    public var destination: Destination?

    public init(id: String, url: URL, name: String, curator: String?, announcedCount: Int?, entries: [TrackEntry]) {
        self.id = id
        self.url = url
        self.name = name
        self.curator = curator
        self.announcedCount = announcedCount
        self.entries = entries
    }

    /// Reprend l'avancement d'une version précédente de la même playlist.
    public mutating func inheritProgress(from old: Playlist) {
        destination = old.destination
        let previous = Dictionary(old.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for index in entries.indices {
            guard let match = previous[entries[index].id] else { continue }
            entries[index].state = match.state
            entries[index].rejected = match.rejected
            if entries[index].track.genre == nil { entries[index].track = match.track }
        }
    }
}
