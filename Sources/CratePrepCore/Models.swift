import Foundation

public struct Track: Codable, Hashable, Sendable {
    public var songID: String
    public var title: String
    public var artist: String
    public var album: String
    public var duration: Double?
    public var composer: String?
    public var artworkTemplate: String?
    /// International code of the recording, identical across services.
    public var isrc: String?
    /// Matching album on Deezer, used to fill in missing details.
    public var deezerAlbumID: Int?
    // Extra details provided by the iTunes Lookup API or Deezer.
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

    /// Title to write for the extended version.
    public var extended: Track {
        var track = self
        guard !Self.isExtended(title) else { return track }
        let short = title.replacingOccurrences(of: #"\s*([\(\[]|-\s)\s*(radio (edit|version|mix)|original( mix)?|edit|single version)\s*([\)\]]|$)"#,
                                               with: "", options: [.regularExpression, .caseInsensitive])
        track.title = (short.isEmpty ? title : short) + " (Extended Mix)"
        // The announced duration is that of the short version.
        track.duration = nil
        return track
    }

    public static func isExtended(_ name: String) -> Bool { TitleWords.words(name.replacingOccurrences(of: "_", with: " ")).contains("extended") }

    /// Takes from `other`, which is the same track, the details missing here.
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

/// Where a file comes from: those in the watched folder are moved, the others are only copied.
public enum FileOrigin: String, Codable, Sendable {
    case inbox, library
}

public enum TrackState: Codable, Hashable, Sendable {
    case missing
    /// Uncertain match: the user decides.
    case review(path: String, origin: FileOrigin, reason: String)
    /// File found, waiting for the destination folder.
    case ready(path: String, origin: FileOrigin)
    case processing(path: String, origin: FileOrigin)
    /// File name, relative to the playlist folder.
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
    /// Stable identifier of a row: the same track can appear twice in the playlist.
    public var id: String
    public var track: Track
    public var state: TrackState = .missing
    public var rejected: Set<String> = []
    /// In a master playlist: the other `songID`s merged with this track.
    public var members: [String]?
    /// In a master playlist: the playlists that contain this track.
    public var sources: [String]?
    /// Excluded track; a file already filed stays in place.
    public var exclusion: Exclusion?
    /// Wanted here even if it is also in another playlist.
    public var allowsCopy: Bool?
    /// Filed file that the new one will replace.
    public var replaces: String?
    /// The file found is the extended version.
    public var isExtended: Bool?
    /// Last unsuccessful attempt on Soulseek.
    public var notFoundAt: Date?
    /// Suspected fake lossless file being offered, and who sent it.
    public var fake: FakeSource?
    /// Check of the filed file.
    public var report: FileReport?
    /// Sizes of the Soulseek files rejected for this track: a new attempt does not come back to them.
    public var refusedSizes: Set<Int64>?

    /// Gives up the proposed file: the old one takes its place back, otherwise the track is missing.
    public mutating func withdraw() {
        state = replaces.map { .done(fileName: $0) } ?? .missing
        // Our file names keep the mention.
        isExtended = replaces.map(Track.isExtended) == true ? true : nil
        replaces = nil
        fake = nil
    }

    /// The track as it must be written in the tags and the file name.
    public var filedTrack: Track { isExtended == true ? track.extended : track }

    /// The check, if it really is about the current filed file.
    public var currentReport: FileReport? {
        guard case .done(let name) = state, let report, report.fileName == name else { return nil }
        return report
    }

    /// Filed in a lossless format, and not a known fake.
    public var isLossless: Bool {
        guard case .done(let name) = state else { return false }
        if let report = currentReport { return report.isLossless && report.doubt == nil && !report.isDamaged }
        return ["flac", "aiff", "aif", "wav"].contains((name as NSString).pathExtension.lowercased())
    }

    /// Every identifier that refers to this track.
    public var songIDs: Set<String> { Set([track.songID] + (members ?? [])) }

    public init(id: String, track: Track) {
        self.id = id
        self.track = track
    }
}

public struct Playlist: Codable, Identifiable, Sendable {
    public var id: String
    /// Absent for a master playlist, which combines several links.
    public var url: URL?
    public var name: String
    public var curator: String?
    /// Number of tracks announced by Apple Music, sometimes higher than what the public page contains.
    public var announcedCount: Int?
    public var entries: [TrackEntry]
    public var destination: Destination?
    /// Combined playlists; absent for an ordinary playlist.
    public var sources: [PlaylistSource]?
    /// Possible duplicate pairs, to settle before downloading or filing.
    public var doubts: [DuplicateDoubt]?
    public var decisions: [DuplicateDecision]?
    public var lastSync: Date?
    /// Tracks rejected in this playlist only.
    public var blacklist: [Track]?
    /// Looks for the extended version of each track first.
    public var prefersExtended: Bool?
    /// rekordbox playlist on the drive that follows the folder.
    public var rekordbox: RekordboxLink?

    public var isMaster: Bool { sources != nil }
    /// Tracks on hold until a doubt is settled.
    public var heldIDs: Set<String> { Set(openDoubts.flatMap { [$0.first, $0.second] }) }

    /// Doubts still worth settling: if one of the two tracks is excluded, there is no duplicate left.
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

    /// Carries over the progress of a previous version of the same playlist.
    public mutating func inheritProgress(from old: Playlist) {
        destination = old.destination
        blacklist = old.blacklist
        prefersExtended = old.prefersExtended
        rekordbox = old.rekordbox
        inheritProgress(from: old.entries)
    }

    /// Carries over the state of known tracks, even if their main identifier changed after a merge.
    public mutating func inheritProgress(from old: [TrackEntry]) {
        let current = Set(entries.map(\.id))
        // A track that is kept retains its own progress: another one cannot take it.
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

    /// Rows of a playlist: a repeated track gets a distinct identifier ("12#2").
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
    /// From least to most advanced.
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
