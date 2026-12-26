import CratePrepCore
import Foundation

/// Dossiers partagés sur Soulseek. slskd relit sa configuration sans redémarrer : les téléchargements continuent.
extension AppModel {
    /// Dossiers des playlists rangées sur une clé branchée. Une playlist à la racine est ignorée : toute la clé deviendrait publique.
    var sharedPlaylists: [(playlist: Playlist, folder: URL)] {
        guard settings.soulseek.sharesPlaylists else { return [] }
        return playlists.compactMap { playlist in
            guard !deniedIDs.contains(playlist.id), let destination = playlist.destination, !destination.relativePath.isEmpty,
                  let folder = destination.resolve(), volumes.contains(where: { destination.isVolume($0) }),
                  FileManager.default.fileExists(atPath: folder.path) else { return nil }
            return (playlist, folder)
        }
    }

    func foldersToShare() -> [SharedFolder] {
        let s = settings.soulseek
        let paths = (s.sharesBuffer ? [s.bufferFolder] : []) + (s.sharedFolder.map { [$0] } ?? [])
            + sharedPlaylists.map(\.folder.standardizedFileURL.path)
        return SharedFolder.list(paths.filter { FileManager.default.fileExists(atPath: $0) })
            .filter { folder in !heldVolumes.contains { folder.isInside($0) } }
    }

    func writeSlskdConfig() throws {
        let s = settings.soulseek, folders = foldersToShare()
        try slskdManager.writeConfig(username: s.username, password: s.password, finishedDir: s.finishedFolder,
                                     incompleteDir: s.incompleteFolder, sharedFolders: folders.map(\.entry))
        writtenShares = folders
        sharesAreStale = false
    }

    /// Met les partages à jour si leur liste a changé, ou si des morceaux ont été rangés depuis.
    func refreshShares() {
        guard slskdStatus == .running, sharesAreStale || foldersToShare() != writtenShares else { return }
        let previous = shareTask
        shareTask = Task {
            await previous?.value
            await applyShares()
        }
    }

    /// Attend une accalmie : inutile de relire toute la clé après chaque morceau.
    func scheduleShareRefresh() {
        staleSharesTask?.cancel()
        guard sharesAreStale else { return refreshShares() }
        staleSharesTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { self?.refreshShares() }
        }
    }

    private func applyShares() async {
        guard slskdStatus == .running else { return }
        let changed = foldersToShare() != writtenShares
        guard changed || sharesAreStale else { return }
        do {
            if changed { try writeSlskdConfig() }
            sharesAreStale = false
            try await shareClient.rescanShares(afterChange: changed, connection: slskdConnection)
            if changed { log.info("Partages Soulseek : \(writtenShares.isEmpty ? "aucun dossier" : writtenShares.map(\.alias).joined(separator: ", "))") }
        } catch { log.error("Partages Soulseek non mis à jour. \(error.localizedDescription)") }
    }

    /// Un envoi en cours garde un fichier ouvert, et la clé ne peut plus être éjectée.
    func holdShares(on volume: URL) async {
        let root = volume.standardizedFileURL.path
        heldVolumes.insert(root)
        let released = writtenShares.filter { $0.isInside(root) }
        guard slskdStatus == .running, !released.isEmpty else { return }
        await shareClient.cancelShareScan(connection: slskdConnection)
        refreshShares()
        await shareTask?.value
        await shareClient.cancelUploads(from: released.map(\.alias), connection: slskdConnection)
    }

    func resumeShares(on volume: URL) {
        heldVolumes.remove(volume.standardizedFileURL.path)
        refreshShares()
    }

    private var slskdConnection: SlskdConnection { SlskdConnection(host: slskdManager.hostURL, apiKey: slskdManager.apiKey) }
}
