import Foundation

/// Why a track is neither searched for, downloaded nor filed.
public enum Exclusion: Codable, Hashable, Sendable {
    /// Rejected in every playlist.
    case blacklisted
    /// Rejected in this playlist only: another one can take it.
    case blacklistedHere
    /// Already planned or filed in another playlist.
    case elsewhere(playlist: String)
}

/// Finds blacklisted tracks and those shared by several playlists.
public struct ExclusionFinder {
    /// Tracks already seen: each one is compared with the others only once.
    private var ids: [Track: Int] = [:]
    private var known: [ComparableTrack] = []
    private var index: [String: [Int]] = [:]
    /// For each track, the ones that are the same. Only sure matches count: a remix remains another track.
    private var twins: [Set<Int>] = []

    public init() {}

    private mutating func id(of track: Track) -> Int {
        if let id = ids[track] { return id }
        let item = ComparableTrack(track), id = known.count, keys = item.keys
        let same = keys.reduce(into: Set<Int>()) { $0.formUnion(index[$1] ?? []) }.filter { item.compare(to: known[$0]) == .same }
        ids[track] = id
        known.append(item)
        twins.append(same.union([id]))
        for twin in same { twins[twin].insert(id) }
        for key in keys { index[key, default: []].append(id) }
        return id
    }

    /// The result follows the order of the playlists and their tracks.
    public mutating func exclusions(in playlists: [Playlist], blacklist: [Track], avoidsCopies: Bool) -> [[Exclusion?]] {
        var result = playlists.map { Array(repeating: Exclusion?.none, count: $0.entries.count) }
        let refused = Set(blacklist.map { id(of: $0) }), refusedIDs = Set(blacklist.map(\.songID))
        let tracks = playlists.map { $0.entries.map { id(of: $0.track) } }
        for (p, playlist) in playlists.enumerated() {
            let own = playlist.blacklist ?? []
            guard !blacklist.isEmpty || !own.isEmpty else { continue }
            let refusedHere = Set(own.map { id(of: $0) }), refusedHereIDs = Set(own.map(\.songID))
            for (e, entry) in playlist.entries.enumerated() {
                let same = twins[tracks[p][e]], songIDs = entry.songIDs
                if !same.isDisjoint(with: refused) || !songIDs.isDisjoint(with: refusedIDs) {
                    result[p][e] = .blacklisted
                } else if !same.isDisjoint(with: refusedHere) || !songIDs.isDisjoint(with: refusedHereIDs) {
                    result[p][e] = .blacklistedHere
                }
            }
        }
        guard avoidsCopies, playlists.count > 1 else { return result }

        // The track goes to the most advanced playlist, then to the first one that has a folder.
        let order = playlists.indices.flatMap { p in playlists[p].entries.indices.map { (p, $0) } }
            .filter { result[$0.0][$0.1] == nil }
            .map { p, e in (rank: playlists[p].entries[e].state.progress >= 3 || playlists[p].entries[e].replaces != nil ? 0 : playlists[p].destination != nil ? 1 : 2, p: p, e: e) }
            .sorted { ($0.rank, $0.p, $0.e) < ($1.rank, $1.p, $1.e) }
        var owners: [Int: [Int]] = [:], ownersByID: [String: [Int]] = [:]
        for (_, p, e) in order {
            let entry = playlists[p].entries[e]
            func isRival(_ other: Int) -> Bool {
                guard other != p else { return false }
                // Two playlists that share a folder also share the file.
                if let a = playlists[p].destination, let b = playlists[other].destination, a.isSamePlace(as: b) { return false }
                return true
            }
            if entry.allowsCopy != true, entry.state.progress < 4, entry.replaces == nil {
                let candidates = twins[tracks[p][e]].flatMap { owners[$0] ?? [] } + entry.songIDs.flatMap { ownersByID[$0] ?? [] }
                if let owner = candidates.filter(isRival).min() {
                    result[p][e] = .elsewhere(playlist: playlists[owner].name)
                    continue
                }
            }
            owners[tracks[p][e], default: []].append(p)
            for id in entry.songIDs { ownersByID[id, default: []].append(p) }
        }
        return result
    }
}
