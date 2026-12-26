import Foundation

public struct Track: Codable, Hashable, Sendable {
    public var songID: String
    public var title: String
    public var artist: String
    public var album: String
    public var duration: Double?
    public var composer: String?
    public var artworkTemplate: String?
    /// Code international de l'enregistrement, identique d'un service à l'autre.
    public var isrc: String?
    /// Album correspondant sur Deezer, pour compléter les informations.
    public var deezerAlbumID: Int?
    // Compléments fournis par l'API iTunes Lookup ou Deezer.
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

    /// Titre à écrire pour la version longue.
    public var extended: Track {
        var track = self
        guard !Self.isExtended(title) else { return track }
        let short = title.replacingOccurrences(of: #"\s*([\(\[]|-\s)\s*(radio (edit|version|mix)|original( mix)?|edit|single version)\s*([\)\]]|$)"#,
                                               with: "", options: [.regularExpression, .caseInsensitive])
        track.title = (short.isEmpty ? title : short) + " (Extended Mix)"
        // La durée annoncée est celle de la version courte.
        track.duration = nil
        return track
    }

    public static func isExtended(_ name: String) -> Bool { TitleWords.words(name.replacingOccurrences(of: "_", with: " ")).contains("extended") }

    /// Prend chez `other`, qui est le même morceau, les informations absentes ici.
    mutating func complete(with other: Track) {
        if album.isEmpty {
            album = other.album
            albumArtist = albumArtist ?? other.albumArtist
            releaseDate = releaseDate ?? other.releaseDate
        }
        duration = duration ?? other.duration
        composer = composer ?? other.composer
        artworkTemplate = artworkTemplate ?? other.artworkTemplate
        isrc = isrc ?? other.isrc
        genre = genre ?? other.genre
        releaseDate = releaseDate ?? other.releaseDate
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

public struct FakeSource: Codable, Hashable, Sendable {
    public var path: String
    public var username: String

    public init(path: String, username: String) {
        self.path = path
        self.username = username
    }
}

public struct TrackEntry: Codable, Identifiable, Hashable, Sendable {
    /// Identifiant stable d'une ligne : un même morceau peut figurer deux fois dans la playlist.
    public var id: String
    public var track: Track
    public var state: TrackState = .missing
    public var rejected: Set<String> = []
    /// Dans une master playlist : les autres `songID` fusionnés avec ce morceau.
    public var members: [String]?
    /// Dans une master playlist : les playlists qui contiennent ce morceau.
    public var sources: [String]?
    /// Morceau écarté ; un fichier déjà rangé reste en place.
    public var exclusion: Exclusion?
    /// Voulu ici même s'il est aussi dans une autre playlist.
    public var allowsCopy: Bool?
    /// Fichier rangé que le nouveau remplacera.
    public var replaces: String?
    /// Le fichier trouvé est la version longue.
    public var isExtended: Bool?
    /// Dernier essai sans succès sur Soulseek.
    public var notFoundAt: Date?
    /// Faux « sans perte » proposé, et qui l'a envoyé.
    public var fake: FakeSource?
    /// Contrôle du fichier rangé.
    public var report: FileReport?
    /// Tailles des fichiers Soulseek refusés pour ce morceau : un nouvel essai n'y revient pas.
    public var refusedSizes: Set<Int64>?

    /// Abandonne le fichier proposé : l'ancien reprend sa place, sinon le morceau manque.
    public mutating func withdraw() {
        state = replaces.map { .done(fileName: $0) } ?? .missing
        // Nos noms de fichiers gardent la mention.
        isExtended = replaces.map(Track.isExtended) == true ? true : nil
        replaces = nil
        fake = nil
    }

    /// Le morceau tel qu'il faut l'écrire dans les tags et le nom du fichier.
    public var filedTrack: Track { isExtended == true ? track.extended : track }

    /// Le contrôle, s'il porte bien sur le fichier rangé actuel.
    public var currentReport: FileReport? {
        guard case .done(let name) = state, let report, report.fileName == name else { return nil }
        return report
    }

    /// Rangé dans un format sans perte, et pas un faux connu.
    public var isLossless: Bool {
        guard case .done(let name) = state else { return false }
        if let report = currentReport { return report.isLossless && report.doubt == nil && !report.isDamaged }
        return ["flac", "aiff", "aif", "wav"].contains((name as NSString).pathExtension.lowercased())
    }

    /// Tous les identifiants qui désignent ce morceau.
    public var songIDs: Set<String> { Set([track.songID] + (members ?? [])) }

    public init(id: String, track: Track) {
        self.id = id
        self.track = track
    }
}

public struct Playlist: Codable, Identifiable, Sendable {
    public var id: String
    /// Absent pour une master playlist, qui réunit plusieurs liens.
    public var url: URL?
    public var name: String
    public var curator: String?
    /// Nombre de morceaux annoncé par Apple Music, parfois supérieur à ce que la page publique contient.
    public var announcedCount: Int?
    public var entries: [TrackEntry]
    public var destination: Destination?
    /// Playlists réunies ; absent pour une playlist ordinaire.
    public var sources: [PlaylistSource]?
    /// Paires peut-être en double, à trancher avant de télécharger ou de ranger.
    public var doubts: [DuplicateDoubt]?
    public var decisions: [DuplicateDecision]?
    public var lastSync: Date?
    /// Morceaux refusés dans cette playlist seulement.
    public var blacklist: [Track]?
    /// Cherche d'abord la version longue de chaque morceau.
    public var prefersExtended: Bool?
    /// Playlist rekordbox de la clé qui suit le dossier.
    public var rekordbox: RekordboxLink?

    public var isMaster: Bool { sources != nil }
    /// Morceaux mis en pause tant qu'un doute n'est pas levé.
    public var heldIDs: Set<String> { Set(openDoubts.flatMap { [$0.first, $0.second] }) }

    /// Doutes encore utiles à trancher : si l'un des deux morceaux est écarté, il n'y a plus de doublon.
    public var openDoubts: [DuplicateDoubt] {
        guard let doubts, !doubts.isEmpty else { return [] }
        let excluded = Set(entries.lazy.filter { $0.exclusion != nil && $0.state.progress < 5 }.map(\.id))
        return doubts.filter { !excluded.contains($0.first) && !excluded.contains($0.second) }
    }

    public init(id: String, url: URL?, name: String, curator: String?, announcedCount: Int?, entries: [TrackEntry]) {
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
        blacklist = old.blacklist
        prefersExtended = old.prefersExtended
        rekordbox = old.rekordbox
        inheritProgress(from: old.entries)
    }

    /// Reprend l'état des morceaux déjà connus, même si leur identifiant principal a changé après une fusion.
    public mutating func inheritProgress(from old: [TrackEntry]) {
        let current = Set(entries.map(\.id))
        // Un morceau conservé garde son propre avancement : un autre ne peut pas le lui prendre.
        let reserved = Set(old.map(\.id)).intersection(current)
        var byKey: [String: [Int]] = [:]
        for (index, entry) in old.enumerated() {
            for key in entry.songIDs.union([entry.id]) { byKey[key, default: []].append(index) }
        }
        var used: Set<Int> = []
        for index in entries.indices {
            let id = entries[index].id
            let found = Set(entries[index].songIDs.union([id]).flatMap { byKey[$0] ?? [] })
                .filter { !used.contains($0) && (old[$0].id == id || !reserved.contains(old[$0].id)) }.sorted()
            guard let best = found.max(by: { old[$0].state.progress < old[$1].state.progress }) else { continue }
            used.formUnion(found)
            entries[index].state = old[best].state
            entries[index].exclusion = old[best].exclusion
            entries[index].replaces = old[best].replaces
            entries[index].isExtended = old[best].isExtended
            entries[index].notFoundAt = old[best].notFoundAt
            entries[index].report = old[best].report
            entries[index].fake = old[best].fake
            if found.contains(where: { old[$0].allowsCopy == true }) { entries[index].allowsCopy = true }
            let refused = found.reduce(into: Set<Int64>()) { $0.formUnion(old[$1].refusedSizes ?? []) }
            entries[index].refusedSizes = refused.isEmpty ? nil : refused
            entries[index].rejected = found.reduce(into: []) { $0.formUnion(old[$1].rejected) }
            if entries[index].track.genre == nil, old[best].track.songID == entries[index].track.songID {
                entries[index].track = old[best].track
            }
        }
    }

    /// Lignes d'une playlist : un morceau répété reçoit un identifiant distinct (« 12#2 »).
    public static func entries(from tracks: [Track]) -> [TrackEntry] {
        var occurrences: [String: Int] = [:]
        return tracks.map { track in
            let count = occurrences[track.songID, default: 0]
            occurrences[track.songID] = count + 1
            return TrackEntry(id: count == 0 ? track.songID : "\(track.songID)#\(count + 1)", track: track)
        }
    }
}

extension TrackState {
    /// Du moins au plus avancé.
    var progress: Int {
        switch self {
        case .missing: 0
        case .review: 1
        case .failed: 2
        case .ready: 3
        case .processing: 4
        case .done: 5
        }
    }
}
