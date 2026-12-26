import Foundation
import CratePrepCore

/// What remains to be settled before taking a drive away.
struct KeyCheck {
    enum Level { case good, info, warning }
    struct Line: Identifiable {
        var id: String
        var level: Level
        var text: String
        var detail: String?
    }

    var lines: [Line] = []

    @MainActor init(_ volume: ExternalVolume, _ model: AppModel) {
        let playlists = model.playlists(on: volume), wanted = playlists.flatMap { playlist in playlist.entries.filter { $0.exclusion == nil } }
        let missing = wanted.filter { $0.state == .missing }.count
        let review = playlists.reduce(0) { let tally = Tally($1); return $0 + tally.review + tally.doubts }
        let waiting = playlists.reduce(0) { $0 + Tally($1).active }
        let filed = playlists.flatMap(\.entries).filter(\.state.isFiled)
        let problems = filed.filter { $0.currentReport?.hasProblem == true }.count
        let unchecked = filed.filter { $0.currentReport?.leadingSilence == nil }.count

        lines.append(missing == 0 ? .init(id: "missing", level: .good, text: L("All tracks are here"))
            : .init(id: "missing", level: .info, text: L("\(missing) tracks missing"), detail: model.spaceSummary(for: playlists)))
        if review > 0 { lines.append(.init(id: "review", level: .warning, text: L("\(review) tracks to review"))) }
        if waiting > 0 { lines.append(.init(id: "waiting", level: .warning, text: L("\(waiting) tracks being filed"))) }
        if problems > 0 {
            lines.append(.init(id: "files", level: .warning, text: L("\(problems) files need attention"), detail: L("The list is further down")))
        } else if unchecked > 0 {
            lines.append(.init(id: "files", level: .info, text: L("\(unchecked) files to check")))
        } else if !filed.isEmpty {
            lines.append(.init(id: "files", level: .good, text: L("No problems in \(filed.count) files")))
        }
        let copies = model.backups.backups.filter { $0.source.isVolume(volume) }
        if copies.isEmpty {
            lines.append(.init(id: "backup", level: .info, text: L("No backup for this drive")))
        }
        for copy in copies {
            let place = copy.target.displayPath
            if model.backups.isRunning(copy.id) {
                lines.append(.init(id: "backup-\(copy.id)", level: .warning, text: L("Backup in progress"), detail: place))
            } else if case .failed(let message) = model.backups.phases[copy.id] {
                lines.append(.init(id: "backup-\(copy.id)", level: .warning, text: L("Backup failed"), detail: message))
            } else if let date = copy.lastSuccess, !model.hasFiled {
                lines.append(.init(id: "backup-\(copy.id)", level: .good, text: L("Backed up \(date.formatted(.relative(presentation: .named)))"), detail: place))
            } else {
                lines.append(.init(id: "backup-\(copy.id)", level: .warning, text: L("Backup out of date"), detail: place))
            }
        }
    }
}

extension Destination {
    /// Is this folder on this volume?
    func isVolume(_ volume: ExternalVolume) -> Bool {
        guard let folder = resolve() else { return false }
        return (folder.standardizedFileURL.path + "/").hasPrefix(volume.url.standardizedFileURL.path + "/")
    }
}
