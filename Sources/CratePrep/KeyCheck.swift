import Foundation
import CratePrepCore

/// Ce qu'il reste à régler avant d'emporter une clé.
struct KeyCheck {
    enum Level { case good, info, warning }
    struct Line: Identifiable {
        var id: String
        var level: Level
        var text: String
        var detail: String?
    }

    var lines: [Line] = []

    private static func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number) \(number > 1 ? many : one)" }

    @MainActor init(_ volume: ExternalVolume, _ model: AppModel) {
        let playlists = model.playlists(on: volume), wanted = playlists.flatMap { playlist in playlist.entries.filter { $0.exclusion == nil } }
        let missing = wanted.filter { $0.state == .missing }.count
        let review = playlists.reduce(0) { let tally = Tally($1); return $0 + tally.review + tally.doubts }
        let waiting = playlists.reduce(0) { $0 + Tally($1).active }
        let filed = playlists.flatMap(\.entries).filter(\.state.isFiled)
        let problems = filed.filter { $0.currentReport?.hasProblem == true }.count
        let unchecked = filed.filter { $0.currentReport?.leadingSilence == nil }.count

        lines.append(missing == 0 ? .init(id: "missing", level: .good, text: "Tous les morceaux sont là")
            : .init(id: "missing", level: .info, text: "\(Self.count(missing, "morceau", "morceaux")) manquant\(missing > 1 ? "s" : "")", detail: model.spaceSummary(for: playlists)))
        if review > 0 { lines.append(.init(id: "review", level: .warning, text: "\(Self.count(review, "morceau", "morceaux")) à vérifier")) }
        if waiting > 0 { lines.append(.init(id: "waiting", level: .warning, text: "\(Self.count(waiting, "morceau", "morceaux")) en cours de rangement")) }
        if problems > 0 {
            lines.append(.init(id: "files", level: .warning, text: "\(Self.count(problems, "fichier", "fichiers")) à revoir", detail: "La liste est plus bas"))
        } else if unchecked > 0 {
            lines.append(.init(id: "files", level: .info, text: "\(Self.count(unchecked, "fichier", "fichiers")) à contrôler"))
        } else if !filed.isEmpty {
            lines.append(.init(id: "files", level: .good, text: "Aucun problème dans \(Self.count(filed.count, "fichier", "fichiers"))"))
        }
        let copies = model.backups.backups.filter { $0.source.isVolume(volume) }
        if copies.isEmpty {
            lines.append(.init(id: "backup", level: .info, text: "Aucune sauvegarde pour cette clé"))
        }
        for copy in copies {
            let place = copy.target.displayPath
            if model.backups.isRunning(copy.id) {
                lines.append(.init(id: "backup-\(copy.id)", level: .warning, text: "Sauvegarde en cours", detail: place))
            } else if case .failed(let message) = model.backups.phases[copy.id] {
                lines.append(.init(id: "backup-\(copy.id)", level: .warning, text: "Sauvegarde impossible", detail: message))
            } else if let date = copy.lastSuccess, !model.hasFiled {
                lines.append(.init(id: "backup-\(copy.id)", level: .good, text: "Sauvegardée \(date.formatted(.relative(presentation: .named)))", detail: place))
            } else {
                lines.append(.init(id: "backup-\(copy.id)", level: .warning, text: "Sauvegarde à refaire", detail: place))
            }
        }
    }
}

extension Destination {
    /// Ce dossier est-il sur ce volume ?
    func isVolume(_ volume: ExternalVolume) -> Bool {
        guard let folder = resolve() else { return false }
        return (folder.standardizedFileURL.path + "/").hasPrefix(volume.url.standardizedFileURL.path + "/")
    }
}
