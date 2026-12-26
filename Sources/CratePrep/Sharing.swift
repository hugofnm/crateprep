import CratePrepCore
import Foundation

/// Folders shared on Soulseek. slskd reads its configuration again without restarting: downloads continue.
extension AppModel {
    /// Folders of the playlists filed on a drive that is plugged in. A playlist at the root is ignored: the whole drive would become public.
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

    /// Updates the shares if their list has changed, or if tracks have been filed since.
    func refreshShares() {
        guard slskdStatus == .running, sharesAreStale || foldersToShare() != writtenShares else { return }
        let previous = shareTask
        shareTask = Task {
            await previous?.value
            await applyShares()
        }
    }

    /// Waits for a lull: no need to read the whole drive again after every track.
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
            if changed { log.info(L("Soulseek shares: \(writtenShares.isEmpty ? L("no folder") : writtenShares.map(\.alias).joined(separator: ", "))")) }
        } catch { log.error(L("Soulseek shares not updated. \(error.localizedDescription)")) }
    }

    /// An upload in progress keeps a file open, and the drive can no longer be ejected.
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
