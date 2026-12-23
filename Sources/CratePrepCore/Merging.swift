import Foundation

/// Une playlist réunie dans une master playlist, telle que lue lors de la dernière synchronisation.
public struct PlaylistSource: Codable, Identifiable, Sendable {
    public var id: String
    public var url: URL
    public var name: String
    public var curator: String?
    public var announcedCount: Int?
    public var tracks: [Track]

    public init?(_ playlist: Playlist) {
        guard let url = playlist.url else { return nil }
        id = playlist.id
        self.url = url
        name = playlist.name
        curator = playlist.curator
        announcedCount = playlist.announcedCount
        tracks = playlist.entries.map(\.track)
    }

    /// La même playlist, redevenue indépendante.
    public var playlist: Playlist {
        Playlist(id: id, url: url, name: name, curator: curator, announcedCount: announcedCount, entries: Playlist.entries(from: tracks))
    }
}

/// Deux morceaux de la master playlist qui sont peut-être le même.
public struct DuplicateDoubt: Codable, Hashable, Identifiable, Sendable {
    public var first: String
    public var second: String
    public var reason: String
    public var id: String { "\(first)|\(second)" }
}

/// Choix de l'utilisateur sur une paire de `songID`.
public struct DuplicateDecision: Codable, Hashable, Sendable {
    public var first: String
    public var second: String
    /// Le morceau à garder s'il s'agit d'un doublon, `nil` si les deux sont différents.
    public var keep: String?

    public init(_ first: String, _ second: String, keep: String?) {
        self.first = first
        self.second = second
        self.keep = keep
    }

    func concerns(_ a: String, _ b: String) -> Bool { (first == a && second == b) || (first == b && second == a) }
}

public struct MergeResult: Sendable {
    public var entries: [TrackEntry]
    public var doubts: [DuplicateDoubt]
}

public enum PlaylistMerger {
    private struct Group {
        var track: Track
        var members: [ComparableTrack]
        var sources: [String]
    }

    /// Réunit les playlists dans l'ordre. Un doublon sûr est fusionné ; un doute est signalé sans rien fusionner.
    public static func merge(_ sources: [PlaylistSource], decisions: [DuplicateDecision]) -> MergeResult {
        var choices: [String: [DuplicateDecision]] = [:]
        for decision in decisions {
            choices[decision.first, default: []].append(decision)
            choices[decision.second, default: []].append(decision)
        }
        var groups: [Group] = []
        var known: [String: Int] = [:]
        var index: [String: Set<Int>] = [:]
        var doubts: [(first: Int, second: Int, reason: String)] = []

        for source in sources {
            for track in source.tracks {
                if let position = known[track.songID] {
                    if !groups[position].sources.contains(source.id) { groups[position].sources.append(source.id) }
                    continue
                }
                let candidate = ComparableTrack(track)
                let own = choices[track.songID] ?? []
                var chosen: (index: Int, keep: String)?
                var same: Int?
                var unsure: [(Int, String)] = []
                let keys = candidate.keys
                var nearby = keys.reduce(into: Set<Int>()) { $0.formUnion(index[$1] ?? []) }
                for decision in own {
                    if let position = known[decision.first] ?? known[decision.second] { nearby.insert(position) }
                }
                for position in nearby.sorted() {
                    let group = groups[position]
                    let decided = own.isEmpty ? [] : group.members.flatMap { member in own.filter { $0.concerns(track.songID, member.track.songID) } }
                    // « Ce sont deux morceaux différents » l'emporte sur toute ressemblance.
                    if decided.contains(where: { $0.keep == nil }) { continue }
                    if let keep = decided.first?.keep {
                        chosen = chosen ?? (position, keep)
                        continue
                    }
                    var reason: String?
                    comparison: for member in group.members {
                        switch candidate.compare(to: member) {
                        case .same:
                            same = same ?? position
                            reason = nil
                            break comparison
                        case .doubt(let text): reason = reason ?? text
                        case .different: break
                        }
                    }
                    if let reason { unsure.append((position, reason)) }
                }
                let position: Int
                if let found = chosen?.index ?? same {
                    position = found
                    if chosen?.keep == track.songID {
                        var kept = track
                        kept.complete(with: groups[position].track)
                        groups[position].track = kept
                    } else {
                        groups[position].track.complete(with: track)
                    }
                    groups[position].members.append(candidate)
                    if !groups[position].sources.contains(source.id) { groups[position].sources.append(source.id) }
                } else {
                    groups.append(Group(track: track, members: [candidate], sources: [source.id]))
                    position = groups.count - 1
                    doubts += unsure.map { ($0.0, position, $0.1) }
                }
                known[track.songID] = position
                for key in keys { index[key, default: []].insert(position) }
            }
        }
        let entries = groups.map { group in
            var entry = TrackEntry(id: group.track.songID, track: group.track)
            let others = group.members.map(\.track.songID).filter { $0 != group.track.songID }
            entry.members = others.isEmpty ? nil : others
            entry.sources = group.sources
            return entry
        }
        return MergeResult(entries: entries, doubts: doubts.map {
            DuplicateDoubt(first: entries[$0.first].id, second: entries[$0.second].id, reason: $0.reason)
        })
    }
}
