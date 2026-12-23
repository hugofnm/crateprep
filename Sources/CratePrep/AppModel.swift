import AppKit
import CratePrepCore
import Observation

struct AppSettings: Codable, Equatable {
    var inbox = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
    var libraryFolders = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music").path]
    var trashOriginals = true
    var soulseek = SoulseekSettings()
}

private struct SavedState: Codable {
    var playlists: [Playlist] = []
    var settings = AppSettings()
}

struct ExternalVolume: Identifiable, Hashable {
    var url: URL
    var name: String
    var id: String { url.path }
}

@MainActor @Observable
final class AppModel {
    private(set) var playlists: [Playlist] = []
    private(set) var volumes: [ExternalVolume] = []
    private(set) var isScanning = false
    private(set) var isImporting = false
    private(set) var refreshing: Set<String> = []
    private(set) var inboxUnreadable = false
    var selection: String?
    var alert: String?
    var settings = AppSettings() {
        didSet {
            guard settings != oldValue, !isLoading else { return }
            save()
            if settings.inbox != oldValue.inbox { watchInbox() }
            if settings.soulseek.username != oldValue.soulseek.username
                || settings.soulseek.password != oldValue.soulseek.password
                || settings.inbox != oldValue.inbox {
                scheduleSlskdRestart()
            }
            requestScan(library: true)
        }
    }

    /// Morceaux en cours de téléchargement via Soulseek (clé = entry ID).
    private(set) var downloading: [String: DownloadProgress] = [:]
    private(set) var slskdStatus = SlskdStatus.stopped
    private(set) var slskdInstalling = false

    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private let client = AppleMusicClient()
    @ObservationIgnored private let slskd = SlskdClient()
    @ObservationIgnored private let index = AudioIndex()
    @ObservationIgnored private let filer = Filer()
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var wantsScan = false
    @ObservationIgnored private var wantsLibraryScan = false
    @ObservationIgnored private let stateFile: URL
    @ObservationIgnored private var slskdRestart: Task<Void, Never>?
    @ObservationIgnored private var activeSearches: [String: String] = [:]
    @ObservationIgnored private(set) var slskdManager: SlskdManager!

    init() {
        // CRATEPREP_DATA permet d'essayer l'app sans toucher aux vraies données.
        let folder = ProcessInfo.processInfo.environment["CRATEPREP_DATA"].map { URL(fileURLWithPath: $0) }
            ?? URL.applicationSupportDirectory.appendingPathComponent("CratePrep")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        stateFile = folder.appendingPathComponent("state.json")
        slskdManager = SlskdManager(appSupport: folder)
        load()
        selection = playlists.first?.id
        refreshVolumes()
        watchInbox()
        if settings.soulseek.enabled { Task { await startSlskd() } }
        let manager = slskdManager!
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            manager.stop()
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshVolumes()
                    self?.requeueFailures()
                    self?.requestScan(library: true)
                }
            }
        }
        requestScan(library: true)
    }

    // MARK: - Playlists

    func importPlaylist(_ text: String) async -> Bool {
        guard !isImporting else { return false }
        isImporting = true
        defer { isImporting = false }
        do {
            let link = try PlaylistLink(text)
            try await fetch(link)
            selection = link.id
            return true
        } catch {
            alert = Self.describe(error)
            return false
        }
    }

    func refresh(_ id: String) async {
        guard let playlist = playlist(id), refreshing.insert(id).inserted else { return }
        defer { refreshing.remove(id) }
        requeueFailures()
        do { try await fetch(PlaylistLink(playlist.url.absoluteString)) } catch { alert = Self.describe(error) }
    }

    private func fetch(_ link: PlaylistLink) async throws {
        var fresh = try await client.playlist(link)
        if let position = playlists.firstIndex(where: { $0.id == fresh.id }) {
            fresh.inheritProgress(from: playlists[position])
            playlists[position] = fresh
        } else {
            playlists.append(fresh)
        }
        save()
        requestScan(library: true)
    }

    func remove(_ id: String) {
        playlists.removeAll { $0.id == id }
        if selection == id { selection = playlists.first?.id }
        save()
    }

    func playlist(_ id: String?) -> Playlist? { playlists.first { $0.id == id } }

    // MARK: - Destination

    func setDestination(_ folder: URL, for id: String) {
        guard let position = playlists.firstIndex(where: { $0.id == id }) else { return }
        guard let destination = Destination(folder: folder) else {
            alert = "Ce dossier est inaccessible."
            return
        }
        let old = playlists[position].destination
        if let old, old.isSamePlace(as: destination) {
            playlists[position].destination = destination
            save()
            return
        }
        // Les morceaux déjà rangés sont recopiés dans le nouveau dossier ; l'ancien n'est pas modifié.
        let oldFolder = old?.resolve()
        for index in playlists[position].entries.indices {
            guard case .done(let name) = playlists[position].entries[index].state else { continue }
            playlists[position].entries[index].state = oldFolder.map {
                .ready(path: $0.appendingPathComponent(name).path, origin: .library)
            } ?? .missing
        }
        playlists[position].destination = destination
        requeueFailures()
        save()
        requestScan(library: true)
    }

    func suggestedFolder(on volume: ExternalVolume, for playlist: Playlist) -> URL {
        volume.url.appendingPathComponent(FileNaming.folderName(for: playlist.name, id: playlist.id), isDirectory: true)
    }

    func chooseDestination(for playlist: Playlist) {
        let panel = Self.folderPanel(message: "Où ranger les morceaux de « \(playlist.name) » ?")
        panel.directoryURL = playlist.destination?.resolve() ?? volumes.first?.url
        if panel.runModal() == .OK, let url = panel.url { setDestination(url, for: playlist.id) }
    }

    static func folderPanel(message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = "Choisir"
        return panel
    }

    // MARK: - Actions sur un morceau

    func accept(_ entry: TrackEntry, in id: String) {
        guard case .review(let path, let origin, _) = entry.state else { return }
        update(id, entry.id) { $0.state = .ready(path: path, origin: origin) }
        save()
        startWorker()
    }

    func reject(_ entry: TrackEntry, in id: String) {
        guard let path = entry.state.path else { return }
        update(id, entry.id) {
            $0.rejected.insert(path)
            $0.state = .missing
        }
        save()
        requestScan(library: true)
    }

    func retry(_ entry: TrackEntry, in id: String) {
        guard case .failed(let path, let origin, _) = entry.state else { return }
        update(id, entry.id) { $0.state = .ready(path: path, origin: origin) }
        save()
        startWorker()
    }

    func assign(_ url: URL, to entry: TrackEntry, in id: String) {
        guard AudioFormat.knownExtensions.contains(url.pathExtension.lowercased()) else {
            alert = "« \(url.lastPathComponent) » n'est pas un fichier audio pris en charge (MP3, FLAC, M4A, AIFF ou WAV)."
            return
        }
        switch entry.state {
        case .done, .processing: return
        default: break
        }
        let path = url.resolvingSymlinksInPath().path
        update(id, entry.id) {
            $0.rejected.remove(path)
            $0.state = .ready(path: path, origin: origin(of: path))
        }
        save()
        startWorker()
    }

    func chooseFile(for entry: TrackEntry, in id: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.directoryURL = URL(fileURLWithPath: settings.inbox)
        panel.message = "Quel fichier correspond à « \(entry.track.title) » ?"
        if panel.runModal() == .OK, let url = panel.url { assign(url, to: entry, in: id) }
    }

    func reveal(_ entry: TrackEntry, in id: String) {
        var url = entry.state.path.map { URL(fileURLWithPath: $0) }
        if case .done(let name) = entry.state { url = playlist(id)?.destination?.resolve()?.appendingPathComponent(name) }
        if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    // MARK: - Analyse et rangement

    func requestScan(library: Bool) {
        wantsScan = true
        if library { wantsLibraryScan = true }
        startWorker()
    }

    /// Une seule tâche analyse et range : deux opérations ne se disputent jamais le même fichier.
    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            // Laisse l'interface s'afficher, et regroupe les événements rapprochés.
            try? await Task.sleep(for: .milliseconds(200))
            await self?.work()
        }
    }

    private func work() async {
        while true {
            if wantsScan {
                let library = wantsLibraryScan
                wantsScan = false
                wantsLibraryScan = false
                isScanning = true
                await scan(library: library)
                isScanning = false
            } else if await !fileNext() {
                break
            }
        }
        worker = nil
    }

    private func scan(library: Bool) async {
        checkFiles()
        propagateDuplicates()
        if library { await findAlreadyFiled() }

        let destinations = playlists.compactMap { $0.destination?.resolve()?.standardizedFileURL.path }
        let inbox = inboxURL, libraries = libraryURLs
        let nested = libraries.filter { $0.path.hasPrefix(inbox.path + "/") }
        inboxUnreadable = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) == nil
        let incoming = await index.candidates(in: [inbox], origin: .inbox, excluding: destinations + nested.map(\.path), settled: 4)
        var candidates = incoming.ready
        if library {
            // Un dossier de la bibliothèque placé dans le dossier surveillé garde ses originaux.
            candidates += await index.candidates(in: nested, origin: .library, excluding: destinations).ready
            candidates += await index.candidates(in: libraries.filter { !nested.contains($0) }, origin: .library,
                                                 excluding: destinations + [inbox.path]).ready
        }
        await match(candidates)
        moveBlockedClaims()
        save()
        if incoming.pending {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.requestScan(library: false)
            }
        }
    }

    /// Un fichier effacé ou déplacé à la main redevient manquant, sauf si son volume est débranché.
    private func checkFiles() {
        for p in playlists.indices {
            let folder = playlists[p].destination?.resolve()
            for e in playlists[p].entries.indices {
                // Un fichier refusé puis effacé peut revenir, corrigé, sous le même nom.
                let gone = playlists[p].entries[e].rejected.filter { !Self.exists($0) && Self.volumeIsMounted($0) }
                playlists[p].entries[e].rejected.subtract(gone)
                switch playlists[p].entries[e].state {
                case .done(let name):
                    if let folder, !Self.exists(folder.appendingPathComponent(name).path) { playlists[p].entries[e].state = .missing }
                case .ready(let path, _), .review(let path, _, _), .failed(let path, _, _):
                    if !Self.exists(path), Self.volumeIsMounted(path) { playlists[p].entries[e].state = .missing }
                case .missing, .processing:
                    break
                }
            }
        }
    }

    private static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private static func volumeIsMounted(_ path: String) -> Bool {
        let parts = path.split(separator: "/", maxSplits: 2)
        guard parts.first == "Volumes", parts.count > 1 else { return true }
        return exists("/Volumes/\(parts[1])")
    }

    private var inboxURL: URL { URL(fileURLWithPath: settings.inbox).resolvingSymlinksInPath() }
    private var libraryURLs: [URL] { settings.libraryFolders.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() } }

    private func origin(of path: String) -> FileOrigin {
        let inbox = inboxURL.path + "/"
        let kept = libraryURLs.contains { $0.path.hasPrefix(inbox) && path.hasPrefix($0.path + "/") }
        return path.hasPrefix(inbox) && !kept ? .inbox : .library
    }

    /// Retente les échecs quand quelque chose a changé (clé, dossier, relance), jamais en boucle.
    private func requeueFailures() {
        for p in playlists.indices {
            for e in playlists[p].entries.indices {
                if case .failed(let path, let origin, _) = playlists[p].entries[e].state {
                    playlists[p].entries[e].state = .ready(path: path, origin: origin)
                }
            }
        }
    }

    /// Un fichier retenu par une playlist sans dossier disponible passe à une autre qui peut le ranger.
    /// La première en recevra ensuite une copie.
    private func moveBlockedClaims() {
        let available = Set(playlists.filter { $0.destination?.resolve() != nil }.map(\.id))
        for blocked in playlists where !available.contains(blocked.id) {
            for entry in blocked.entries {
                guard case .ready(_, .inbox) = entry.state else { continue }
                for other in playlists where available.contains(other.id) {
                    guard let target = other.entries.first(where: { $0.track.songID == entry.track.songID && $0.state.isOpen }) else { continue }
                    update(other.id, target.id) { $0.state = entry.state }
                    update(blocked.id, entry.id) { $0.state = .missing }
                    break
                }
            }
        }
    }

    /// Un morceau rangé pour une playlist sert aussi aux autres.
    private func propagateDuplicates() {
        var filed: [String: URL] = [:]
        for playlist in playlists {
            guard let folder = playlist.destination?.resolve() else { continue }
            for entry in playlist.entries {
                if case .done(let name) = entry.state {
                    filed[entry.track.songID] = folder.appendingPathComponent(name)
                }
            }
        }
        for p in playlists.indices {
            let own = (playlists[p].destination?.resolve()?.path).map { $0 + "/" }
            for e in playlists[p].entries.indices {
                switch playlists[p].entries[e].state {
                case .missing, .review: break
                default: continue
                }
                guard let path = filed[playlists[p].entries[e].track.songID]?.path else { continue }
                // Deux playlists peuvent partager un dossier : le fichier y est déjà.
                if let own, path.hasPrefix(own) {
                    playlists[p].entries[e].state = .done(fileName: String(path.dropFirst(own.count)))
                } else {
                    playlists[p].entries[e].state = .ready(path: path, origin: .library)
                }
            }
        }
    }

    /// Repère ce qui se trouve déjà dans le dossier de chaque playlist.
    private func findAlreadyFiled() async {
        for playlist in playlists {
            guard let folder = playlist.destination?.resolve()?.resolvingSymlinksInPath() else { continue }
            // Restes d'une copie interrompue (clé arrachée, app quittée).
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            where name.hasPrefix(".crateprep-") && name.hasSuffix(".tmp") {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            let claimed = Set(playlist.entries.compactMap { entry -> String? in
                if case .done(let name) = entry.state { name } else { nil }
            })
            let root = folder.standardizedFileURL.path + "/"
            let present = await index.candidates(in: [folder], origin: .inbox).ready
                .filter { !claimed.contains(String($0.path.dropFirst(root.count))) }
            let open = playlist.entries.filter { $0.state.isOpen }.map { (key: $0.id, entry: $0) }
            guard !present.isEmpty, !open.isEmpty else { continue }
            let matches = await Task.detached { TrackMatcher().match(open, with: present) }.value
            for match in matches where match.verdict == .certain && match.candidate.path.hasPrefix(root) {
                update(playlist.id, match.entryKey) {
                    if $0.state.isOpen { $0.state = .done(fileName: String(match.candidate.path.dropFirst(root.count))) }
                }
            }
        }
        propagateDuplicates()
    }

    private func match(_ candidates: [AudioCandidate]) async {
        // Un fichier déjà attribué à un morceau n'est pas proposé à un autre.
        let taken = Set(playlists.flatMap(\.entries).compactMap { entry -> String? in
            switch entry.state {
            case .ready(let path, .inbox), .processing(let path, .inbox), .failed(let path, .inbox, _): path
            default: nil
            }
        })
        let available = candidates.filter { !taken.contains($0.path) }
        let open = playlists.flatMap { playlist in
            playlist.entries.filter { $0.state.isOpen }.map { (key: "\(playlist.id)\n\($0.id)", entry: $0) }
        }
        guard !available.isEmpty, !open.isEmpty else { return }
        let matches = await Task.detached(priority: .userInitiated) { TrackMatcher().match(open, with: available) }.value
        for match in matches {
            let key = match.entryKey.split(separator: "\n").map(String.init)
            let path = match.candidate.path, origin = match.candidate.origin
            update(key[0], key[1]) { entry in
                guard entry.state.isOpen, !entry.rejected.contains(path) else { return }
                switch match.verdict {
                case .certain: entry.state = .ready(path: path, origin: origin)
                case .review(let reason): entry.state = .review(path: path, origin: origin, reason: reason)
                }
            }
        }
    }

    /// Range le prochain fichier prêt. Renvoie `false` quand il n'y a plus rien à faire.
    private func fileNext() async -> Bool {
        for playlist in playlists {
            guard let destination = playlist.destination, let folder = destination.resolve() else { continue }
            for entry in playlist.entries {
                guard case .ready(let path, let origin) = entry.state, Self.volumeIsMounted(path) else { continue }
                update(playlist.id, entry.id) { $0.state = .processing(path: path, origin: origin) }
                let state: TrackState
                do {
                    let name = try await filer.file(URL(fileURLWithPath: path), track: entry.track, into: folder,
                                                    trashOriginal: origin == .inbox && settings.trashOriginals)
                    state = .done(fileName: name)
                } catch {
                    // Clé débranchée en pleine copie : on reprendra à son retour.
                    state = destination.resolve() == nil ? .ready(path: path, origin: origin)
                        : .failed(path: path, origin: origin, message: Self.describe(error))
                }
                let changed = self.playlist(playlist.id)?.destination != destination
                update(playlist.id, entry.id) {
                    if changed, case .done(let name) = state {
                        // Le dossier a changé pendant la copie : le morceau suit.
                        $0.state = .ready(path: folder.appendingPathComponent(name).path, origin: .library)
                    } else {
                        $0.state = state
                    }
                }
                propagateDuplicates()
                save()
                return true
            }
        }
        return false
    }

    private func update(_ playlistID: String, _ entryID: String, _ change: (inout TrackEntry) -> Void) {
        guard let p = playlists.firstIndex(where: { $0.id == playlistID }),
              let e = playlists[p].entries.firstIndex(where: { $0.id == entryID }) else { return }
        change(&playlists[p].entries[e])
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? URLError {
            return error.code == .notConnectedToInternet ? "Pas de connexion Internet." : "Connexion impossible. Réessaie dans un instant."
        }
        return error.localizedDescription
    }

    // MARK: - Soulseek

    private var slskdConnection: SlskdConnection {
        SlskdConnection(host: slskdManager.hostURL, apiKey: slskdManager.apiKey)
    }

    func installSlskd() async {
        guard !slskdInstalling else { return }
        slskdInstalling = true
        slskdStatus = .installing("")
        do {
            try await slskdManager.install { [weak self] message in
                Task { @MainActor in self?.slskdStatus = .installing(message) }
            }
            slskdInstalling = false
            await startSlskd()
        } catch {
            slskdInstalling = false
            slskdStatus = .error(Self.describe(error))
        }
    }

    func startSlskd() async {
        let s = settings.soulseek
        guard s.enabled, !s.username.isEmpty, !s.password.isEmpty else {
            slskdStatus = .stopped
            return
        }
        if !slskdManager.isInstalled {
            slskdStatus = .notInstalled
            return
        }
        slskdStatus = .starting
        do {
            try slskdManager.writeConfig(username: s.username, password: s.password, downloadDir: settings.inbox)
            try slskdManager.start()
            try await slskdManager.waitForLogin()
            slskdStatus = .running
        } catch {
            slskdStatus = .error(Self.describe(error))
        }
    }

    func stopSlskd() {
        slskdManager.stop()
        slskdStatus = .stopped
    }

    /// Attend la fin de la saisie, pour ne pas s'identifier à chaque lettre tapée.
    private func scheduleSlskdRestart() {
        slskdRestart?.cancel()
        guard settings.soulseek.enabled, slskdStatus == .running || slskdStatus == .starting else { return }
        slskdRestart = Task {
            repeat {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
            } while slskdStatus == .starting
            guard settings.soulseek.enabled, slskdStatus != .stopped else { return }
            await restartSlskd()
        }
    }

    func restartSlskd() async {
        stopSlskd()
        await startSlskd()
    }

    func downloadTrack(_ entry: TrackEntry, in playlistID: String) {
        guard settings.soulseek.enabled, slskdStatus == .running, downloading[entry.id] == nil else { return }
        downloading[entry.id] = DownloadProgress(status: .searching)
        Task { await performDownload(entry, in: playlistID) }
    }

    func downloadAllMissing(in playlistID: String) {
        guard let playlist = playlist(playlistID), settings.soulseek.enabled, slskdStatus == .running else { return }
        for entry in playlist.entries where entry.state == .missing && downloading[entry.id] == nil {
            downloading[entry.id] = DownloadProgress(status: .searching)
            Task { await performDownload(entry, in: playlistID) }
        }
    }

    func cancelDownload(_ entryID: String) {
        if let searchID = activeSearches.removeValue(forKey: entryID) {
            Task { await slskd.deleteSearch(searchID, connection: slskdConnection) }
        }
        downloading.removeValue(forKey: entryID)
    }

    private func performDownload(_ entry: TrackEntry, in playlistID: String) async {
        let conn = slskdConnection
        let query = "\(entry.track.artist) \(entry.track.title)"
        do {
            let searchID = try await slskd.search(query, connection: conn)
            activeSearches[entry.id] = searchID
            downloading[entry.id] = DownloadProgress(status: .searching)

            var best: SlskdPicker.Scored?
            // slskd peut ne livrer les résultats qu'à la fin de la recherche : on attend jusqu'à une minute.
            for attempt in 0..<20 {
                try await Task.sleep(for: .seconds(attempt < 3 ? 2 : 3))
                guard downloading[entry.id] != nil else { return }
                let results = try await slskd.searchResults(searchID, connection: conn)
                if let responses = results.responses {
                    best = SlskdPicker.bestFile(from: responses, track: entry.track, preferences: settings.soulseek)
                }
                let done = results.isCompleted
                if best != nil && (done || attempt >= 4) { break }
                if done { break }
            }

            activeSearches.removeValue(forKey: entry.id)
            await slskd.deleteSearch(searchID, connection: conn)

            guard let pick = best else {
                downloading[entry.id] = DownloadProgress(status: .failed("Aucun résultat"))
                scheduleDownloadCleanup(entry.id)
                return
            }

            downloading[entry.id] = DownloadProgress(status: .downloading, detail: pick.file.displayName)

            let request = SlskdDownloadRequest(filename: pick.file.filename, size: pick.file.size)
            try await slskd.download(username: pick.username, files: [request], connection: conn)

            downloading[entry.id] = DownloadProgress(status: .waiting, detail: pick.file.displayName)
            scheduleDownloadCleanup(entry.id)
        } catch {
            guard downloading[entry.id] != nil else { return }
            downloading[entry.id] = DownloadProgress(status: .failed(Self.describe(error)))
            scheduleDownloadCleanup(entry.id)
        }
    }

    private func scheduleDownloadCleanup(_ entryID: String) {
        Task {
            try? await Task.sleep(for: .seconds(30))
            if case .waiting = downloading[entryID]?.status { downloading.removeValue(forKey: entryID) }
            if case .failed = downloading[entryID]?.status { downloading.removeValue(forKey: entryID) }
        }
    }

    // MARK: - Volumes et surveillance

    private func refreshVolumes() {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsInternalKey, .volumeIsReadOnlyKey, .volumeIsLocalKey]
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
        volumes = mounted.compactMap { url in
            guard url.path.hasPrefix("/Volumes/"), let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsInternal != true, values.volumeIsReadOnly != true, values.volumeIsLocal == true else { return nil }
            return ExternalVolume(url: url, name: values.volumeName ?? url.lastPathComponent)
        }
    }

    private func watchInbox() {
        watcher?.stop()
        watcher = FolderWatcher(folder: URL(fileURLWithPath: settings.inbox)) { [weak self] in
            MainActor.assumeIsolated { self?.requestScan(library: false) }
        }
    }

    // MARK: - Sauvegarde

    private func load() {
        // Sinon, modifier les réglages déclencherait une sauvegarde avant la lecture des playlists.
        isLoading = true
        defer { isLoading = false }
        guard let data = try? Data(contentsOf: stateFile) else { return }
        do {
            let saved = try JSONDecoder().decode(SavedState.self, from: data)
            playlists = saved.playlists
            settings = saved.settings
        } catch {
            // Garde l'ancien fichier de côté au lieu de l'écraser.
            let backup = stateFile.deletingPathExtension().appendingPathExtension("illisible-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: stateFile, to: backup)
            alert = "Les données de CratePrep étaient illisibles. Une copie a été gardée : \(backup.lastPathComponent)"
        }
        for p in playlists.indices {
            for e in playlists[p].entries.indices {
                if case .processing(let path, let origin) = playlists[p].entries[e].state {
                    playlists[p].entries[e].state = .ready(path: path, origin: origin)
                }
            }
        }
        requeueFailures()
    }

    private func save() {
        do {
            try JSONEncoder().encode(SavedState(playlists: playlists, settings: settings)).write(to: stateFile, options: .atomic)
        } catch {
            alert = "Sauvegarde impossible : \(error.localizedDescription)"
        }
    }
}

extension TrackState {
    var path: String? {
        switch self {
        case .review(let path, _, _), .ready(let path, _), .processing(let path, _), .failed(let path, _, _): path
        case .missing, .done: nil
        }
    }

    /// Encore à la recherche d'un fichier.
    var isOpen: Bool {
        switch self {
        case .missing, .review: true
        default: false
        }
    }
}

struct DownloadProgress: Equatable {
    enum Status: Equatable {
        case searching
        case downloading
        case waiting
        case failed(String)
    }
    var status: Status
    var detail: String?
}

enum SlskdStatus: Equatable {
    case stopped
    case notInstalled
    case installing(String)
    case starting
    case running
    case error(String)
}
