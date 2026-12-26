import AppKit
import CratePrepCore
import Observation

struct AppSettings: Codable, Equatable {
    var inbox = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
    var libraryFolders = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music").path]
    var trashOriginals = true
    /// Un morceau commun à plusieurs playlists n'est rangé qu'une fois.
    var avoidsCopies = true
    var syncsOnLaunch = true
    /// Ouvre rekordbox pour lui faire analyser les nouveaux morceaux des playlists liées.
    var analysesAutomatically = false
    var soulseek = SoulseekSettings()

    init() {}

    /// Un réglage absent d'une ancienne sauvegarde prend sa valeur par défaut, au lieu de rendre tout le fichier illisible.
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        inbox = try box.decodeIfPresent(String.self, forKey: .inbox) ?? inbox
        libraryFolders = try box.decodeIfPresent([String].self, forKey: .libraryFolders) ?? libraryFolders
        trashOriginals = try box.decodeIfPresent(Bool.self, forKey: .trashOriginals) ?? trashOriginals
        avoidsCopies = try box.decodeIfPresent(Bool.self, forKey: .avoidsCopies) ?? avoidsCopies
        syncsOnLaunch = try box.decodeIfPresent(Bool.self, forKey: .syncsOnLaunch) ?? syncsOnLaunch
        analysesAutomatically = try box.decodeIfPresent(Bool.self, forKey: .analysesAutomatically) ?? analysesAutomatically
        soulseek = try box.decodeIfPresent(SoulseekSettings.self, forKey: .soulseek) ?? soulseek
    }
}

private struct SavedState: Codable {
    var playlists: [Playlist] = []
    var settings = AppSettings()
    var blacklist: [Track]?
    var backups: [Backup]?
}

/// Morceau pour lequel la fenêtre de recherche est ouverte.
struct ManualSearch: Identifiable {
    var entry: TrackEntry
    var playlistID: String
    var id: String { "\(playlistID)\n\(entry.id)" }
}

/// Un morceau dans une playlist.
struct EntryKey: Hashable, Identifiable {
    var playlist: String
    var entry: String
    var id: String { "\(playlist)\n\(entry)" }
}

/// Une action qu'on peut encore annuler.
struct UndoAction: Identifiable {
    let id = UUID()
    var label: String
    /// Fichiers à garder tant que l'annulation est possible.
    var files: [String] = []
    var undo: @MainActor () -> Void
}

/// Message bref en bas de la fenêtre.
struct Notice: Equatable {
    var id = UUID()
    var text: String
    var undoID: UUID?
}

struct ExternalVolume: Identifiable, Hashable {
    var url: URL
    var name: String
    var id: String { url.path }
}

@MainActor @Observable
final class AppModel {
    private(set) var playlists: [Playlist] = []
    /// Morceaux à ne jamais télécharger ni ranger, quelle que soit la playlist.
    private(set) var blacklist: [Track] = []
    var manualSearch: ManualSearch?
    private(set) var volumes: [ExternalVolume] = []
    /// Clés que macOS ne sait pas écrire, comme le NTFS : elles peuvent être formatées.
    private(set) var readOnlyVolumes: [ExternalVolume] = []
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
            let new = settings.soulseek, old = oldValue.soulseek
            downloads.settings = new
            if new.username != old.username || new.password != old.password
                || new.cacheFolder != old.cacheFolder || new.sharedFolder != old.sharedFolder
                || new.sharesBuffer != old.sharesBuffer || new.bufferFolder != old.bufferFolder || new.bufferCount != old.bufferCount {
                scheduleSlskdRestart()
            }
            if new.sharesPlaylists != old.sharesPlaylists { refreshShares() }
            var others = settings
            others.soulseek = old
            others.syncsOnLaunch = oldValue.syncsOnLaunch
            others.analysesAutomatically = oldValue.analysesAutomatically
            if settings.analysesAutomatically, !oldValue.analysesAutomatically {
                RekordboxImporter.askPermission()
                rekordbox.request()
            }
            if others != oldValue || new.cacheFolder != old.cacheFolder { requestScan(library: true) }
            if new.autoDownload, !old.autoDownload { downloadMissing() }
        }
    }

    let log: ActivityLog
    let downloads: DownloadCenter
    let backups: BackupCenter
    let rekordbox: RekordboxCenter
    let preview = PreviewPlayer()
    /// Change à chaque volume branché ou débranché.
    private(set) var mountRevision = 0
    /// Morceaux rangés à contrôler, un par un.
    private(set) var inspectionQueue: [EntryKey] = []
    private(set) var inspectionTotal = 0
    private(set) var slskdStatus = SlskdStatus.stopped
    private(set) var slskdInstalling = false

    /// Résultat de la dernière synchronisation, jusqu'à la fermeture de l'app.
    private(set) var syncReports: [String: SyncReport] = [:]

    @ObservationIgnored private var isLoading = false
    /// Change à chaque fusion appliquée, pour repérer celles calculées sur des données dépassées.
    @ObservationIgnored private var mergeRevision = 0
    @ObservationIgnored private let client = PlaylistClient()
    @ObservationIgnored private let index = AudioIndex()
    @ObservationIgnored private let filer = Filer()
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var wantsScan = false
    @ObservationIgnored private var wantsLibraryScan = false
    @ObservationIgnored private let stateFile: URL
    @ObservationIgnored private var slskdRestart: Task<Void, Never>?
    /// Fichiers téléchargés pour un morceau précis, en attente d'analyse (clé = entry ID).
    @ObservationIgnored private var delivered: [String: (path: String, date: Date)] = [:]
    /// Un morceau vient d'être rangé : la sauvegarde suit quand tout est calme.
    private(set) var hasFiled = false { didSet { if hasFiled, settings.soulseek.sharesPlaylists { sharesAreStale = true } } }
    /// Dossiers actuellement connus de slskd.
    @ObservationIgnored var writtenShares: [SharedFolder] = []
    /// Des morceaux ont été rangés depuis la dernière lecture des partages.
    @ObservationIgnored var sharesAreStale = false
    /// Clés en cours d'éjection, qu'il ne faut plus partager.
    @ObservationIgnored var heldVolumes: Set<String> = []
    @ObservationIgnored var shareTask: Task<Void, Never>?
    @ObservationIgnored var staleSharesTask: Task<Void, Never>?
    @ObservationIgnored let shareClient = SlskdClient()
    /// Playlists dont macOS refuse de montrer le dossier.
    private(set) var deniedIDs: Set<String> = []
    /// Place libre pour chaque playlist, relevée pendant l'analyse.
    private(set) var freeSpace: [String: Int64] = [:]
    /// Vérification d'une clé avant départ.
    private(set) var preparation: String?
    /// Clé en cours de formatage.
    private(set) var formatting: String?
    private(set) var undoActions: [UndoAction] = []
    private(set) var notice: Notice?
    @ObservationIgnored private var launchSynced: Set<String> = []
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    @ObservationIgnored private var exclusionFinder = ExclusionFinder()
    @ObservationIgnored private var sweepScheduled = false
    /// Manquants déjà demandés automatiquement : un échec n'est pas relancé en boucle.
    @ObservationIgnored private var autoRequested: Set<String> = []
    @ObservationIgnored let slskdManager: SlskdManager

    init() {
        // CRATEPREP_DATA permet d'essayer l'app sans toucher aux vraies données.
        let folder = ProcessInfo.processInfo.environment["CRATEPREP_DATA"].map { URL(fileURLWithPath: $0) }
            ?? URL.applicationSupportDirectory.appendingPathComponent("CratePrep")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        stateFile = folder.appendingPathComponent("state.json")
        slskdManager = SlskdManager(appSupport: folder)
        log = ActivityLog(folder: folder)
        downloads = DownloadCenter(connection: SlskdConnection(host: slskdManager.hostURL, apiKey: slskdManager.apiKey), log: log, folder: folder)
        backups = BackupCenter(log: log, folder: folder)
        rekordbox = RekordboxCenter(log: log, folder: folder)
        load()
        backups.onChange = { [weak self] in self?.save() }
        rekordbox.jobs = { [weak self] in self?.rekordboxJobs() }
        rekordbox.canAnalyse = { [weak self] in
            guard let self, self.settings.analysesAutomatically else { return .off }
            // rekordbox passe devant quelques secondes : pas pendant que l'utilisateur tape ou que des morceaux arrivent encore.
            let isIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) > 15
            return self.worker == nil && !self.downloads.isBusy && self.preparation == nil && isIdle ? .now : .later
        }
        rekordbox.onSync = { [weak self] id, playlist, volume, result in
            guard let self, let p = self.playlists.firstIndex(where: { $0.id == id }), var link = self.playlists[p].rekordbox, link.playlist == playlist else { return }
            link.synced = result.synced
            link.volume = volume
            link.lastSync = Date()
            self.playlists[p].rekordbox = link
            self.save()
        }
        backups.onRestore = { [weak self] old, new in self?.moveKey(from: old, to: new) }
        downloads.settings = settings.soulseek
        downloads.onFinish = { [weak self] item, file, doubt in
            self?.receive(file.resolvingSymlinksInPath().path, for: item, doubt: doubt)
        }
        downloads.onFailure = { [weak self] item in
            if !item.isChosen { self?.markNotFound(item.id) }
        }
        let wanted = Set(playlists.flatMap(\.openEntries).filter { $0.state == .missing }.map(\.id)
                         + playlists.flatMap(\.entries).filter { $0.replaces != nil && $0.state.isFiled }.map(\.id))
        downloads.restore { wanted.contains($0) }
        for item in downloads.items where item.failure != nil && !item.isChosen { markNotFound(item.id, keepsDate: true) }
        selection = playlists.first?.id
        refreshVolumes()
        watchInbox()
        if settings.soulseek.enabled { Task { await startSlskd() } }
        let manager = slskdManager
        manager.onUnexpectedExit = { [weak self] in
            Task { @MainActor in
                guard let self, self.slskdStatus == .running else { return }
                self.downloads.engineStopped()
                self.slskdStatus = .error("slskd s'est arrêté. \(self.slskdManager.lastLogMessage() ?? "")")
                self.log.error("slskd s'est arrêté tout seul")
            }
        }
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
                    guard name == NSWorkspace.didMountNotification else { return }
                    self?.backups.startAutomatic()
                    self?.syncOnLaunch()
                }
            }
        }
        // Une clé ne s'éjecte pas pendant qu'un extrait ou un envoi la lit.
        center.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main) { [weak self] notification in
            let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                self?.preview.stop()
                self?.rekordbox.releaseKeys()
                guard let self, let volume, !self.heldVolumes.contains(volume.standardizedFileURL.path) else { return }
                Task {
                    await self.holdShares(on: volume)
                    // Si l'éjection a échoué, le partage reprend.
                    try? await Task.sleep(for: .seconds(20))
                    self.resumeShares(on: volume)
                }
            }
        }
        requestScan(library: true)
        backups.startAutomatic()
        syncOnLaunch()
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(600))
                guard let self else { return }
                self.retryNotFound()
            }
        }
    }

    // MARK: - Playlists

    func importPlaylist(_ text: String) async -> Bool {
        guard !isImporting else { return false }
        isImporting = true
        defer { isImporting = false }
        do {
            let link = try await client.link(text)
            if let known = playlist(link.id), isOffline(known) {
                selection = known.id
                return true
            }
            if let master = playlists.first(where: { $0.sources?.contains { $0.id == link.id } == true }) {
                selection = master.id
                alert = "Cette playlist fait déjà partie de « \(master.name) »."
                return true
            }
            try await fetch(link)
            selection = link.id
            return true
        } catch {
            alert = Self.describe(error)
            return false
        }
    }

    /// Récupère les morceaux ajoutés depuis la dernière fois.
    /// `quietly` : une erreur va dans le journal, sans fenêtre.
    func refresh(_ id: String, quietly: Bool = false) async {
        guard let playlist = playlist(id), !isOffline(playlist), refreshing.insert(id).inserted else { return }
        defer { refreshing.remove(id) }
        requeueFailures()
        if playlist.isMaster { return await syncMaster(playlist) }
        guard let url = playlist.url else { return }
        do {
            let before = Set(playlist.entries.map(\.id))
            try await fetch(PlaylistLink(url.absoluteString))
            guard let updated = self.playlist(id) else { return }
            syncReports[id] = SyncReport(newIDs: Set(updated.entries.map(\.id)).subtracting(before))
        } catch {
            if quietly { log.warning("\(playlist.name) : synchronisation impossible. \(Self.describe(error))") } else { alert = Self.describe(error) }
        }
    }

    /// Une fois par ouverture, dès que la clé de la playlist est là.
    private func syncOnLaunch() {
        guard settings.syncsOnLaunch else { return }
        let ids = playlists.filter { !isOffline($0) && !launchSynced.contains($0.id) }.map(\.id)
        launchSynced.formUnion(ids)
        guard !ids.isEmpty else { return }
        Task {
            for id in ids {
                await refresh(id, quietly: true)
                if let report = syncReports[id], !report.newIDs.isEmpty, let name = playlist(id)?.name { log.info("\(name) : \(report.summary)") }
            }
        }
    }

    func refreshAll() async {
        for id in playlists.map(\.id) { await refresh(id) }
    }

    private func fetch(_ link: PlaylistLink) async throws {
        var fresh = try await client.playlist(link, known: playlist(link.id)?.entries.map(\.track) ?? [])
        fresh.lastSync = Date()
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
        guard isEditable(id) else { return }
        playlists.removeAll { $0.id == id }
        rekordbox.forget(id)
        if selection == id { selection = playlists.first?.id }
        save()
    }

    func rename(_ id: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let position = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[position].name = name
        save()
    }

    func playlist(_ id: String?) -> Playlist? { playlists.first { $0.id == id } }

    /// La clé de cette playlist est débranchée : on peut encore chercher et télécharger, mais pas la modifier.
    func isOffline(_ playlist: Playlist) -> Bool {
        _ = mountRevision
        return playlist.destination.map { $0.resolve() == nil || deniedIDs.contains(playlist.id) } ?? false
    }

    private func isEditable(_ id: String) -> Bool { playlist(id).map { !isOffline($0) } ?? true }

    // MARK: - Master playlists

    /// Réunit des playlists déjà importées et d'autres données par leur lien. Rien n'est créé si un lien échoue.
    func createMaster(named name: String, from ids: Set<String>, links: [String]) async -> Bool {
        let id = "master:\(UUID().uuidString)"
        let empty = Playlist(id: id, url: nil, name: name, curator: nil, announcedCount: nil, entries: [])
        guard await addSources(ids, links: links, to: id, creating: empty) else { return false }
        selection = id
        return true
    }

    func addSources(_ ids: Set<String>, links: [String], to masterID: String, creating new: Playlist? = nil) async -> Bool {
        guard !isImporting, isEditable(masterID) else { return false }
        isImporting = true
        defer { isImporting = false }
        var absorbed = ids
        var fetched: [PlaylistSource] = []
        for text in links {
            do {
                let link = try await client.link(text)
                if playlist(link.id) != nil { absorbed.insert(link.id); continue }
                if let source = PlaylistSource(try await client.playlist(link)) { fetched.append(source) }
            } catch {
                alert = "\(text)\n\(Self.describe(error))"
                return false
            }
        }
        if let offline = playlists.first(where: { absorbed.contains($0.id) && isOffline($0) }) {
            alert = "La clé de « \(offline.name) » est débranchée. Branche-la avant de réunir cette playlist."
            return false
        }
        await rebuild(masterID, creating: new, absorbing: absorbed) { sources, _ in
            for source in fetched where !sources.contains(where: { $0.id == source.id }) { sources.append(source) }
        }
        return true
    }

    /// La playlist redevient indépendante, avec l'avancement de ses morceaux.
    func detach(_ sourceID: String, from masterID: String) async {
        guard let master = playlist(masterID), !isOffline(master), let source = master.sources?.first(where: { $0.id == sourceID }) else { return }
        await rebuild(masterID) { sources, _ in sources.removeAll { $0.id == sourceID } }
        guard playlist(sourceID) == nil else { return }
        var single = source.playlist
        single.inheritProgress(from: Self.relocate(master.entries, from: master.destination, to: nil))
        playlists.append(single)
        save()
    }

    /// `keep` : le morceau à garder, ou `nil` si ce sont deux morceaux différents.
    func decide(_ doubt: DuplicateDoubt, keep: String?, in masterID: String) async {
        guard isEditable(masterID) else { return }
        await rebuild(masterID) { _, decisions in
            Self.set(DuplicateDecision(doubt.first, doubt.second, keep: keep), in: &decisions)
        }
    }

    /// Annule une fusion : ce morceau n'est pas le même que les autres du groupe.
    func separate(_ songID: String, from entry: TrackEntry, in masterID: String) async {
        guard isEditable(masterID) else { return }
        await rebuild(masterID) { _, decisions in
            for other in entry.songIDs where other != songID { Self.set(DuplicateDecision(songID, other, keep: nil), in: &decisions) }
        }
    }

    func forgetDecisions(in masterID: String) async {
        guard isEditable(masterID) else { return }
        await rebuild(masterID) { _, decisions in decisions = [] }
    }

    private static func set(_ decision: DuplicateDecision, in decisions: inout [DuplicateDecision]) {
        decisions.removeAll { Set([$0.first, $0.second]) == Set([decision.first, decision.second]) }
        decisions.append(decision)
    }

    private func syncMaster(_ master: Playlist) async {
        var fresh: [String: PlaylistSource] = [:]
        var failures: [String] = []
        for source in master.sources ?? [] {
            do {
                let link = try PlaylistLink(source.url.absoluteString)
                fresh[source.id] = PlaylistSource(try await client.playlist(link, known: source.tracks))
            } catch { failures.append("\(source.name) : \(Self.describe(error))") }
        }
        let before = master.entries.reduce(into: Set<String>()) { $0.formUnion($1.songIDs) }
        await rebuild(master.id) { sources, _ in
            for index in sources.indices { if let update = fresh[sources[index].id] { sources[index] = update } }
        }
        guard let position = playlists.firstIndex(where: { $0.id == master.id }) else { return }
        if failures.isEmpty { playlists[position].lastSync = Date() }
        let added = playlists[position].entries.filter { $0.songIDs.isDisjoint(with: before) }.map(\.id)
        syncReports[master.id] = SyncReport(newIDs: Set(added), failures: failures)
        save()
    }

    /// Refait la fusion puis l'applique d'un coup : un doublon n'est jamais visible, rangé ou téléchargé entre-temps.
    private func rebuild(_ id: String, creating new: Playlist? = nil, absorbing absorbed: Set<String> = [],
                         _ edit: (inout [PlaylistSource], inout [DuplicateDecision]) -> Void) async {
        while let master = playlist(id) ?? new {
            var sources = master.sources ?? [], decisions = master.decisions ?? []
            for playlist in playlists where absorbed.contains(playlist.id) && !sources.contains(where: { $0.id == playlist.id }) {
                if let source = PlaylistSource(playlist) { sources.append(source) }
            }
            edit(&sources, &decisions)
            let revision = mergeRevision, inputs = (sources, decisions)
            let result = await Task.detached(priority: .userInitiated) { PlaylistMerger.merge(inputs.0, decisions: inputs.1) }.value
            guard revision == mergeRevision else { continue }
            mergeRevision += 1

            // L'avancement a pu changer pendant le calcul : on repart de l'état actuel.
            guard var merged = playlist(id) ?? new else { return }
            var progress = merged.entries
            for playlist in playlists where absorbed.contains(playlist.id) {
                progress += Self.relocate(playlist.entries, from: playlist.destination, to: merged.destination)
                if let refused = playlist.blacklist { merged.blacklist = (merged.blacklist ?? []) + refused }
            }
            merged.sources = sources
            merged.decisions = decisions
            merged.entries = result.entries
            merged.doubts = result.doubts
            merged.inheritProgress(from: progress)
            playlists.removeAll { absorbed.contains($0.id) }
            if let position = playlists.firstIndex(where: { $0.id == id }) { playlists[position] = merged } else { playlists.append(merged) }
            save()
            requestScan(library: true)
            return
        }
    }

    /// Les morceaux déjà rangés ailleurs sont recopiés dans le nouveau dossier ; l'ancien n'est pas modifié.
    private static func relocate(_ entries: [TrackEntry], from old: Destination?, to new: Destination?) -> [TrackEntry] {
        if let old, let new, old.isSamePlace(as: new) { return entries }
        let folder = old?.resolve()
        return entries.map { entry in
            var entry = entry
            // Un remplacement en cours visait l'ancien dossier.
            if entry.replaces != nil { entry.withdraw() }
            guard case .done(let name) = entry.state else { return entry }
            var moved = entry
            moved.state = folder.map { .ready(path: $0.appendingPathComponent(name).path, origin: .library) } ?? .missing
            return moved
        }
    }

    // MARK: - Destination

    /// `keyIsLost` : la clé actuelle ne reviendra pas.
    func setDestination(_ folder: URL, for id: String, keyIsLost: Bool = false) {
        guard keyIsLost || isEditable(id), let position = playlists.firstIndex(where: { $0.id == id }) else { return }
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
        playlists[position].entries = Self.relocate(playlists[position].entries, from: old, to: destination)
        playlists[position].destination = destination
        requeueFailures()
        save()
        requestScan(library: true)
    }

    func suggestedFolder(on volume: ExternalVolume, for playlist: Playlist) -> URL {
        volume.url.appendingPathComponent(FileNaming.folderName(for: playlist.name, id: playlist.id), isDirectory: true)
    }

    /// Une clé vient d'être recréée : les playlists la suivent, avec les mêmes noms de fichiers.
    private func moveKey(from old: Destination, to new: Destination) {
        for p in playlists.indices {
            guard let destination = playlists[p].destination, destination.isOnSameVolume(as: old) else { continue }
            playlists[p].destination = destination.moved(to: new)
        }
        save()
        requestScan(library: true)
        show("« \(new.volumeName) » est restaurée")
    }

    func chooseDestination(for playlist: Playlist, keyIsLost: Bool = false) {
        let panel = Self.folderPanel(message: "Où ranger les morceaux de « \(playlist.name) » ?")
        panel.directoryURL = playlist.destination?.resolve() ?? volumes.first?.url
        if panel.runModal() == .OK, let url = panel.url { setDestination(url, for: playlist.id, keyIsLost: keyIsLost) }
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

    // MARK: - rekordbox

    /// `playlist` désigne la playlist rekordbox de la clé ; `nil` pour ne plus la suivre.
    func link(_ id: String, to playlist: [String]?) {
        guard let p = playlists.firstIndex(where: { $0.id == id }), playlists[p].rekordbox?.playlist != playlist else { return }
        playlists[p].rekordbox = playlist.map { RekordboxLink(playlist: $0) }
        rekordbox.forget(id)
        save()
        if playlist != nil { rekordbox.request(after: .zero) }
    }

    /// Remet dans la playlist rekordbox les fichiers du dossier qui en ont été sortis.
    func restoreWithdrawn(_ id: String) {
        guard !rekordbox.isSyncing, let paths = rekordbox.withdrawn[id], let p = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[p].rekordbox?.synced.subtract(paths)
        save()
        rekordbox.linkChanged(id)
    }

    /// Pendant un formatage ou une restauration, un dossier incomplet passerait pour un tri.
    private func rekordboxJobs() -> [RekordboxCenter.Job]? {
        guard formatting == nil, !backups.backups.contains(where: { backups.isRunning($0.id) }) else { return nil }
        return playlists.compactMap { playlist in
            guard let link = playlist.rekordbox, !deniedIDs.contains(playlist.id), let destination = playlist.destination,
                  let folder = destination.resolve(), let volume = destination.volumeRoot() else { return nil }
            let order = playlist.entries.compactMap { entry -> (name: String, track: Track)? in
                if case .done(let name) = entry.state { (name, entry.filedTrack) } else { nil }
            }
            // À la racine, nos propres écritures relanceraient la surveillance sans fin.
            return RekordboxCenter.Job(id: playlist.id, link: link, folder: folder, volume: volume, volumeID: destination.volumeUUID ?? destination.volumePath,
                                       order: order, canWatch: !destination.relativePath.isEmpty)
        }
    }

    // MARK: - Morceaux écartés

    /// `playlistID` limite le refus à une playlist ; sans lui, il vaut partout.
    func blacklist(_ entries: [TrackEntry], onlyIn playlistID: String? = nil) {
        var added: Set<String> = []
        editBlacklist(of: playlistID) { list in
            for entry in entries where !list.contains(where: { $0.songID == entry.track.songID }) {
                list.append(entry.track)
                added.insert(entry.track.songID)
            }
        }
        let before = playlists
        let place = playlist(playlistID).map { " de \($0.name)" } ?? ""
        for entry in entries { log.info("Liste noire\(place) : \(entry.track.artist) – \(entry.track.title)") }
        exclusionsChanged()
        guard !added.isEmpty else { return }
        // Les fichiers déjà trouvés pour ces morceaux reviennent avec eux.
        let lost = before.flatMap { playlist in
            playlist.entries.filter { old in
                old.state.path != nil && self.playlist(playlist.id)?.entries.first { $0.id == old.id }?.state != old.state
            }.map { (key: EntryKey(playlist: playlist.id, entry: $0.id), entry: $0) }
        }
        let label = entries.count == 1 ? "« \(entries[0].track.title) » en liste noire" : "\(entries.count) morceaux en liste noire"
        offerUndo(label, files: lost.compactMap(\.entry.state.path)) { [weak self] in
            guard let self else { return }
            self.editBlacklist(of: playlistID) { list in list.removeAll { added.contains($0.songID) } }
            self.exclusionsChanged()
            for item in lost { _ = self.bringBack(item.entry, at: item.key) }
            self.save()
        }
    }

    /// Retire aussi les versions identiques venues d'un autre service.
    func unblacklist(_ track: Track, alsoKnownAs songIDs: Set<String> = [], onlyIn playlistID: String? = nil) {
        let item = ComparableTrack(track)
        editBlacklist(of: playlistID) { list in
            list.removeAll { $0.songID == track.songID || songIDs.contains($0.songID) || ComparableTrack($0).compare(to: item) == .same }
        }
        exclusionsChanged()
    }

    private func editBlacklist(of playlistID: String?, _ change: (inout [Track]) -> Void) {
        guard let playlistID else { return change(&blacklist) }
        guard let p = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        var list = playlists[p].blacklist ?? []
        change(&list)
        playlists[p].blacklist = list.isEmpty ? nil : list
    }

    /// Range le morceau dans cette playlist même s'il est déjà dans une autre.
    func allowCopy(_ entry: TrackEntry, in id: String) {
        update(id, entry.id) { $0.allowsCopy = true }
        exclusionsChanged()
    }

    private func exclusionsChanged() {
        applyExclusions()
        save()
        requestScan(library: true)
    }

    private func applyExclusions() {
        let result = exclusionFinder.exclusions(in: playlists, blacklist: blacklist, avoidsCopies: settings.avoidsCopies)
        for p in playlists.indices {
            for e in playlists[p].entries.indices where playlists[p].entries[e].exclusion != result[p][e] {
                playlists[p].entries[e].exclusion = result[p][e]
                guard result[p][e] != nil else { continue }
                switch playlists[p].entries[e].state {
                case .missing, .processing, .done: break
                // Le fichier trouvé redevient disponible pour une autre playlist.
                case .review, .ready, .failed: playlists[p].entries[e].withdraw()
                }
                let id = playlists[p].entries[e].id
                // Un téléchargement déjà lancé peut encore servir à une autre playlist.
                let isWanted = playlists.indices.contains { q in
                    playlists[q].entries.indices.contains { result[q][$0] == nil && playlists[q].entries[$0].id == id }
                }
                if !isWanted, downloads[id] != nil { downloads.cancel(id) }
            }
        }
    }

    // MARK: - Actions sur un morceau

    func accept(_ entry: TrackEntry, in id: String) {
        guard case .review(let path, let origin, _) = entry.state else { return }
        update(id, entry.id) {
            $0.state = .ready(path: path, origin: origin)
            $0.fake = nil
        }
        save()
        startWorker()
    }

    /// `isRefusal` : l'utilisateur a dit non à ce fichier, au lieu d'en choisir un autre.
    func reject(_ entry: TrackEntry, in id: String, isRefusal: Bool = true) {
        guard let path = entry.state.path else { return }
        // Le morceau manque à nouveau : on doit pouvoir relancer sa recherche.
        if downloads[entry.id]?.phase == .done { downloads.cancel(entry.id) }
        var blocked: String?
        if isRefusal, settings.soulseek.blocksFakeSenders, let fake = entry.fake, fake.path == path,
           !settings.soulseek.blockedUsers.contains(fake.username) {
            block(fake.username)
            blocked = fake.username
        }
        let size = isRefusal && isDownload(path)
            ? (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) : nil
        update(id, entry.id) {
            $0.rejected.insert(path)
            if let size { $0.refusedSizes = ($0.refusedSizes ?? []).union([size]) }
            $0.withdraw()
        }
        preview.stop()
        save()
        requestScan(library: true)
        guard isRefusal else { return }
        offerUndo("Fichier refusé pour « \(entry.track.title) »\(blocked.map { ", \($0) bloqué" } ?? "")", files: [path]) { [weak self] in
            guard let self else { return }
            if let blocked { self.settings.soulseek.blockedUsers.removeAll { $0 == blocked } }
            if !self.bringBack(entry, at: EntryKey(playlist: id, entry: entry.id)) {
                self.alert = "Ce fichier n'est plus disponible, ou le morceau a changé entre-temps."
            }
            self.save()
        }
    }

    // MARK: - Annulation

    private func offerUndo(_ label: String, files: [String] = [], _ undo: @escaping @MainActor () -> Void) {
        let action = UndoAction(label: label, files: files, undo: undo)
        undoActions.append(action)
        if undoActions.count > 20 { undoActions.removeFirst() }
        show(label, undo: action.id)
    }

    /// Annule la dernière action, ou celle du message affiché.
    func undo(_ id: UUID? = nil) {
        guard let index = id.map({ id in undoActions.firstIndex { $0.id == id } }) ?? undoActions.indices.last else { return }
        let action = undoActions.remove(at: index)
        notice = nil
        log.info("Annulé : \(action.label)")
        action.undo()
    }

    private func show(_ text: String, undo: UUID? = nil) {
        let notice = Notice(text: text, undoID: undo)
        self.notice = notice
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if self?.notice == notice { self?.notice = nil }
        }
    }

    /// Rend à un morceau le fichier qu'il avait, s'il est encore libre.
    private func bringBack(_ old: TrackEntry, at key: EntryKey) -> Bool {
        guard let path = old.state.path, Self.exists(path), let now = playlist(key.playlist)?.entries.first(where: { $0.id == key.entry }),
              now.exclusion == nil, now.state == .missing || (old.replaces != nil && now.state.isFiled),
              !playlists.contains(where: { $0.entries.contains { $0.state.path == path } }) else { return false }
        update(key.playlist, key.entry) {
            $0.rejected.remove(path)
            $0.state = old.state
            $0.replaces = old.replaces
            $0.isExtended = old.isExtended
            $0.fake = old.fake
            $0.refusedSizes = old.refusedSizes
        }
        startWorker()
        return true
    }

    /// Remet l'ancien fichier à la place de celui qui l'a remplacé.
    private func undoReplacement(_ key: EntryKey, trashed: URL, old: String, new: String, report: FileReport?, in folder: URL) {
        guard playlist(key.playlist)?.entries.first(where: { $0.id == key.entry })?.state == .done(fileName: new) else {
            alert = "Ce morceau a changé entre-temps."
            return
        }
        preview.stop()
        Task {
            do {
                try await filer.restore(trashed, as: old, replacing: new, in: folder)
                update(key.playlist, key.entry) {
                    $0.state = .done(fileName: old)
                    $0.replaces = nil
                    $0.isExtended = Track.isExtended(old) ? true : nil
                    $0.report = report
                }
                hasFiled = true
                save()
                requestScan(library: false)
            } catch { alert = "Annulation impossible. \(Self.describe(error))" }
        }
    }

    // MARK: - Départ

    /// Playlists rangées sur ce volume.
    func playlists(on volume: ExternalVolume) -> [Playlist] { playlists.filter { $0.destination?.isVolume(volume) == true } }

    func isBusy(_ volume: ExternalVolume) -> Bool {
        isScanning || !inspectionQueue.isEmpty || preparation != nil || formatting != nil
            || playlists(on: volume).contains { Tally($0).active > 0 }
            || backups.backups.contains { backups.isRunning($0.id) } || rekordbox.isSyncing || rekordbox.analysing != nil
    }

    /// Contrôle les fichiers qui ne l'ont pas été, puis met la sauvegarde à jour.
    func prepare(_ volume: ExternalVolume) async {
        guard preparation == nil else { return }
        defer { preparation = nil }
        preparation = "Contrôle des fichiers…"
        inspect(playlists(on: volume).flatMap { playlist in
            playlist.entries.filter { $0.state.isFiled && $0.currentReport?.leadingSilence == nil }
                .map { EntryKey(playlist: playlist.id, entry: $0.id) }
        })
        while !inspectionQueue.isEmpty || isScanning { try? await Task.sleep(for: .milliseconds(300)) }
        if playlists(on: volume).contains(where: { $0.rekordbox != nil }), !backups.backups.contains(where: { backups.isRunning($0.id) }) {
            preparation = "Playlists rekordbox…"
            await rekordbox.syncNow()
        }
        preparation = "Sauvegarde…"
        let copies = backups.backups.filter { $0.source.isVolume(volume) }.map(\.id)
        backupTask?.cancel()
        hasFiled = false
        for id in copies { backups.start(id) }
        while copies.contains(where: { backups.isRunning($0) }) { try? await Task.sleep(for: .milliseconds(300)) }
    }

    func eject(_ volume: ExternalVolume) async {
        guard !isBusy(volume) else { return }
        preview.stop()
        await holdShares(on: volume.url)
        defer { resumeShares(on: volume.url) }
        do {
            try await Task.detached { try NSWorkspace.shared.unmountAndEjectDevice(at: volume.url) }.value
            show("Tu peux retirer « \(volume.name) »")
        } catch { alert = "« \(volume.name) » est encore utilisée. Ferme les apps qui s'en servent, rekordbox par exemple, puis réessaie." }
    }

    /// Change le nom de la clé : les playlists et les sauvegardes la suivent.
    func rename(_ volume: ExternalVolume, _ disk: KeyDisk, to name: String) async {
        guard !isBusy(volume), let old = Destination(folder: volume.url) else { return }
        preview.stop()
        await holdShares(on: volume.url)
        defer { resumeShares(on: volume.url) }
        do {
            let url = try await Task.detached { try disk.rename(volume: volume.url, to: name) }.value
            refreshVolumes()
            guard let new = Destination(folder: url) else { return }
            for p in playlists.indices {
                guard let destination = playlists[p].destination, destination.isOnSameVolume(as: old) else { continue }
                playlists[p].destination = destination.moved(to: new)
            }
            backups.rename(old, to: new)
            // Ces annulations visent des fichiers par leur ancien chemin.
            undoActions = []
            save()
            requestScan(library: true)
            log.info("Clé « \(old.volumeName) » renommée « \(new.volumeName) »")
            show("La clé s'appelle maintenant « \(new.volumeName) »")
        } catch {
            log.error(Self.describe(error))
            alert = Self.describe(error)
        }
    }

    /// Efface la clé, puis y remet les dossiers des playlists et, au choix, le contenu de la sauvegarde.
    func format(_ volume: ExternalVolume, _ disk: KeyDisk, name: String, adding ids: Set<String>, restoring backupID: String?) async {
        guard !isBusy(volume) else { return }
        if let backupID {
            // On n'efface que si la copie est là, et ailleurs que sur ce disque.
            guard let backup = backups.backups.first(where: { $0.id == backupID }), let copy = backup.resolveTarget(),
                  FileManager.default.fileExists(atPath: copy.path), !disk.volumes.contains(backup.target.volumeName) else {
                alert = "La sauvegarde n'est pas accessible. Rien n'a été effacé."
                return
            }
        }
        formatting = volume.id
        defer { formatting = nil }
        preview.stop()
        await holdShares(on: volume.url)
        defer { resumeShares(on: volume.url) }
        let moved = playlists(on: volume).map(\.id)
        // Un remplacement annulable vise une corbeille qui va disparaître.
        undoActions = []
        log.info("Formatage de « \(volume.name) » (\(disk.identifier), \(disk.size.formatted(.byteCount(style: .file))))")
        let root: URL
        do { root = try await Task.detached { try disk.erase(volume: volume.url, named: name) }.value } catch {
            log.error(Self.describe(error))
            alert = Self.describe(error)
            return
        }
        refreshVolumes()
        guard let key = Destination(folder: root) else {
            alert = "La clé est formatée, mais illisible. Débranche-la puis rebranche-la."
            return
        }
        log.info("« \(key.volumeName) » est formatée en FAT32")
        for id in moved + ids {
            guard let playlist = playlist(id) else { continue }
            let place = playlist.destination?.moved(to: key).relativePath ?? FileNaming.folderName(for: playlist.name, id: id)
            let folder = place.isEmpty ? root : root.appendingPathComponent(place, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Avec une sauvegarde, les morceaux gardent leur état jusqu'à leur retour.
            if backupID == nil || !moved.contains(id) { setDestination(folder, for: id, keyIsLost: true) }
        }
        if let backupID { backups.restore(backupID, to: key) } else { show("« \(key.volumeName) » est prête") }
    }

    /// Place à prévoir pour ce qui n'est pas encore rangé.
    func neededSpace(for playlists: [Playlist], in format: AudioPreference) -> Int64 {
        playlists.reduce(0) { sum, playlist in
            let tracks = playlist.entries.filter { $0.exclusion == nil && !$0.state.isFiled && $0.replaces == nil }.map(\.track)
            return sum + SpaceEstimate.bytes(for: tracks, extended: playlist.prefersExtended == true, format: format, rules: settings.soulseek.conversionRules)
        }
    }

    private var mainFormat: AudioPreference { settings.soulseek.preferredFormats.first ?? .aiff }

    /// Ce qui manque ne tiendra pas, en comptant toutes les playlists de la même clé.
    func usage(of volume: ExternalVolume) async -> KeyUsage? {
        let folders = playlists(on: volume).compactMap { playlist in playlist.destination?.resolve().map { (id: playlist.id, name: playlist.name, url: $0) } }
        return await Task.detached(priority: .utility) { KeyUsage(volume: volume.url, folders: folders) }.value
    }

    func isShortOfSpace(_ playlist: Playlist) -> Bool {
        guard let free = freeSpace[playlist.id], let destination = playlist.destination else { return false }
        return neededSpace(for: playlists.filter { $0.destination?.isOnSameVolume(as: destination) == true }, in: mainFormat) > free
    }

    func spaceSummary(for playlists: [Playlist]) -> String {
        let style = ByteCountFormatStyle(style: .file)
        var text = "Environ \(neededSpace(for: playlists, in: mainFormat).formatted(style)) à prévoir en \(mainFormat.label)"
        if mainFormat != .mp3 { text += " (\(neededSpace(for: playlists, in: .mp3).formatted(style)) en MP3)" }
        if let free = playlists.compactMap({ freeSpace[$0.id] }).first { text += ", \(free.formatted(style)) libres" }
        return text
    }

    func retry(_ entry: TrackEntry, in id: String) {
        guard case .failed(let path, let origin, _) = entry.state else { return }
        update(id, entry.id) { $0.state = .ready(path: path, origin: origin) }
        save()
        startWorker()
    }

    /// Refait un fichier rangé : format, tags et jaquette.
    func rebuild(_ entry: TrackEntry, in id: String) {
        guard case .done(let name) = entry.state, let folder = playlist(id)?.destination?.resolve() else { return }
        update(id, entry.id) {
            $0.replaces = name
            $0.state = .ready(path: folder.appendingPathComponent(name).path, origin: .library)
        }
        save()
        startWorker()
    }

    func assign(_ url: URL, to entry: TrackEntry, in id: String) {
        guard AudioFormat.knownExtensions.contains(url.pathExtension.lowercased()) else {
            alert = "« \(url.lastPathComponent) » n'est pas un fichier audio pris en charge (MP3, FLAC, M4A, AIFF ou WAV)."
            return
        }
        guard entry.exclusion == nil else { return }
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
        if let url = file(of: entry, in: id) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    /// Le fichier proposé ou rangé, s'il est accessible.
    private func file(of entry: TrackEntry, in id: String) -> URL? {
        if case .done(let name) = entry.state { return playlist(id)?.destination?.resolve()?.appendingPathComponent(name) }
        return entry.state.path.map { URL(fileURLWithPath: $0) }
    }

    func listen(to entry: TrackEntry, in id: String) {
        guard let url = file(of: entry, in: id), preview.toggle(EntryKey(playlist: id, entry: entry.id).id, url) else {
            alert = "Ce fichier ne peut pas être lu."
            return
        }
    }

    // MARK: - Contrôle des fichiers rangés

    /// Contrôle tous les fichiers rangés dont la clé est branchée.
    func inspectAll() {
        inspect(playlists.filter { !isOffline($0) }.flatMap { playlist in
            playlist.entries.filter(\.state.isFiled).map { EntryKey(playlist: playlist.id, entry: $0.id) }
        })
    }

    func stopInspection() {
        inspectionQueue = []
        inspectionTotal = 0
    }

    private func inspect(_ keys: [EntryKey]) {
        let new = keys.filter { !inspectionQueue.contains($0) }
        if inspectionQueue.isEmpty { inspectionTotal = 0 }
        inspectionQueue += new
        inspectionTotal += new.count
        startWorker()
    }

    /// Contrôle le prochain fichier. Renvoie `false` quand il n'y en a plus.
    private func inspectNext() async -> Bool {
        guard let key = inspectionQueue.first else { return false }
        if let entry = playlist(key.playlist)?.entries.first(where: { $0.id == key.entry }), case .done(let name) = entry.state,
           let url = file(of: entry, in: key.playlist) {
            var report = await Task.detached(priority: .utility) { await FileInspector.inspect(url, fileName: name) }.value
            // Ce qui a été accepté le reste, tant que le problème est le même.
            if let old = entry.currentReport, old.isAccepted, let new = report, old.isSameFinding(as: new) { report?.isAccepted = true }
            if let report { update(key.playlist, key.entry) { $0.report = report } }
        }
        if inspectionQueue.first == key { inspectionQueue.removeFirst() }
        if inspectionQueue.isEmpty {
            inspectionTotal = 0
            save()
        }
        return true
    }

    func acceptReport(_ entry: TrackEntry, in id: String) {
        update(id, entry.id) { $0.report?.isAccepted = true }
        save()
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
            } else if await fileNext() {
                continue
            } else if await !inspectNext() {
                break
            }
        }
        worker = nil
        if playlists.contains(where: { $0.rekordbox != nil }) { rekordbox.request() }
        if hasFiled { scheduleBackup() }
        scheduleShareRefresh()
    }

    /// Attend une accalmie : inutile de relancer la sauvegarde après chaque morceau.
    private func scheduleBackup() {
        backupTask?.cancel()
        backupTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.hasFiled = false
            self.backups.startAutomatic()
        }
    }

    /// macOS peut demander l'autorisation de lire un dossier : la question se pose ici, sans figer la fenêtre.
    private func openFolders() async {
        let folders = playlists.compactMap { playlist in playlist.destination?.resolve().map { (playlist.id, $0) } }
        let others = [inboxURL] + libraryURLs
        let (denied, free) = await Task.detached { () -> (Set<String>, [String: Int64]) in
            var denied: Set<String> = [], free: [String: Int64] = [:]
            for (id, folder) in folders {
                do { _ = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch let error as CocoaError {
                    if error.code == .fileReadNoPermission { denied.insert(id) }
                } catch {}
                free[id] = Self.freeSpace(at: folder)
            }
            for folder in others { _ = try? FileManager.default.contentsOfDirectory(atPath: folder.path) }
            return (denied, free)
        }.value
        if denied != deniedIDs { deniedIDs = denied }
        if free != freeSpace { freeSpace = free }
    }

    /// Le dossier d'une playlist n'existe parfois pas encore : son volume répond à sa place.
    private nonisolated static func freeSpace(at folder: URL) -> Int64? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        return (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
    }

    private func scan(library: Bool) async {
        await openFolders()
        checkFiles()
        propagateDuplicates()
        if library { await findAlreadyFiled() }

        let destinations = playlists.compactMap { $0.destination?.resolve()?.standardizedFileURL.path }
        let inbox = inboxURL, cache = cacheURL, libraries = libraryURLs
        let nested = libraries.filter { $0.path.hasPrefix(inbox.path + "/") }
        inboxUnreadable = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) == nil
        let incoming = await index.candidates(in: [inbox, cache], origin: .inbox,
                                               excluding: destinations + nested.map(\.path) + [settings.soulseek.incompleteFolder.path, doubtfulURL.path], settled: 4)
        var candidates = incoming.ready
        if library {
            // Un dossier de la bibliothèque placé dans le dossier surveillé garde ses originaux.
            candidates += await index.candidates(in: nested, origin: .library, excluding: destinations + [cache.path]).ready
            candidates += await index.candidates(in: libraries.filter { !nested.contains($0) }, origin: .library,
                                                 excluding: destinations + [inbox.path, cache.path]).ready
        }
        await match(candidates)
        adoptDeliveries()
        moveBlockedClaims()
        sweepCache()
        save()
        if incoming.pending {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.requestScan(library: false)
            }
        }
        if settings.soulseek.autoDownload { downloadMissing() }
    }

    /// Un fichier choisi à la main est rangé sans autre question ; les autres passent par la reconnaissance.
    /// Un faux « sans perte » ou un fichier dont l'app n'est pas sûre demande toujours l'avis de l'utilisateur.
    private func receive(_ path: String, for item: DownloadItem, doubt: String?) {
        let isExtended = item.gotExtended ? true : nil
        let fake = !item.gotFake ? nil : item.sender.map { FakeSource(path: path, username: $0) }
        for playlist in playlists {
            guard let entry = playlist.entries.first(where: { $0.id == item.id }), entry.replaces != nil, entry.state.isFiled else { continue }
            update(playlist.id, entry.id) {
                $0.isExtended = isExtended
                $0.fake = fake
                $0.state = doubt.map { .review(path: path, origin: .inbox, reason: $0.prefix(1).uppercased() + $0.dropFirst()) }
                    ?? .ready(path: path, origin: .inbox)
            }
            save()
            startWorker()
            return
        }
        // Une version longue ne ressemble pas au morceau de la playlist : son nom a déjà été vérifié.
        if item.isChosen || item.gotExtended || doubt != nil {
            for playlist in playlists {
                guard let entry = playlist.openEntries.first(where: { $0.id == item.id }) else { continue }
                update(playlist.id, entry.id) { $0.isExtended = isExtended; $0.fake = fake }
                if let doubt {
                    update(playlist.id, entry.id) {
                        $0.state = .review(path: path, origin: .inbox, reason: doubt.prefix(1).uppercased() + doubt.dropFirst())
                    }
                    save()
                    return
                }
                assign(URL(fileURLWithPath: path), to: entry, in: playlist.id)
                return
            }
        }
        delivered[item.id] = (path, Date())
        requestScan(library: false)
    }

    /// Efface du cache les téléchargements que plus aucun morceau n'attend (refusés, en double, écartés).
    private func sweepCache() {
        // Sans playlist, rien ne dit à quoi servent ces fichiers.
        guard !playlists.isEmpty else { return }
        let kept = Set(playlists.flatMap(\.entries).compactMap(\.state.path) + delivered.values.map(\.path)
                       + undoActions.flatMap(\.files) + downloads.heldFiles.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        var swept = AudioScanner.sweep(cacheURL, olderThan: 120, keeping: kept)
        if !downloads.isBusy {
            let doubtful = AudioScanner.sweep(doubtfulURL, olderThan: 120, keeping: kept)
            swept = (swept.count + doubtful.count, swept.bytes + doubtful.bytes)
        }
        if swept.count > 0 { log.info("Cache : \(swept.count) fichiers inutilisés effacés (\(swept.bytes.formatted(.byteCount(style: .file))))") }
        guard !sweepScheduled, (AudioScanner.files(in: cacheURL) + AudioScanner.files(in: doubtfulURL)).contains(where: { !kept.contains($0.path) }) else { return }
        sweepScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(130))
            self?.sweepScheduled = false
            self?.requestScan(library: false)
        }
    }

    /// Un fichier téléchargé pour un morceau, mais pas reconnu avec certitude, est proposé pour ce morceau.
    private func adoptDeliveries() {
        // Le même délai que pour les fichiers du cache, pour laisser sa chance à la reconnaissance.
        for (id, file) in delivered where Date().timeIntervalSince(file.date) > 4.5 {
            delivered[id] = nil
            let taken = playlists.contains { $0.entries.contains { $0.state.path == file.path } }
            guard !taken, Self.exists(file.path) else { continue }
            for playlist in playlists {
                guard let entry = playlist.openEntries.first(where: { $0.id == id }), entry.state == .missing,
                      !entry.rejected.contains(file.path) else { continue }
                update(playlist.id, id) {
                    $0.state = .review(path: file.path, origin: .inbox, reason: "Téléchargé, mais titre ou artiste différent")
                }
                log.warning("À vérifier : \((file.path as NSString).lastPathComponent)")
                break
            }
        }
    }

    /// Un fichier effacé ou déplacé à la main redevient manquant, sauf si son volume est débranché.
    private func checkFiles() {
        for p in playlists.indices {
            // Un dossier interdit paraîtrait vide.
            let folder = deniedIDs.contains(playlists[p].id) ? nil : playlists[p].destination?.resolve()
            for e in playlists[p].entries.indices {
                // Un fichier refusé puis effacé peut revenir, corrigé, sous le même nom.
                let gone = playlists[p].entries[e].rejected.filter { !Self.exists($0) && Self.volumeIsMounted($0) }
                playlists[p].entries[e].rejected.subtract(gone)
                switch playlists[p].entries[e].state {
                case .done(let name):
                    if let folder, !Self.exists(folder.appendingPathComponent(name).path) { playlists[p].entries[e].state = .missing }
                case .ready(let path, _), .review(let path, _, _), .failed(let path, _, _):
                    if !Self.exists(path), Self.volumeIsMounted(path) { playlists[p].entries[e].withdraw() }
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
    /// Téléchargements Soulseek terminés, en attente de rangement.
    private var cacheURL: URL { settings.soulseek.finishedFolder.resolvingSymlinksInPath() }
    private var doubtfulURL: URL { settings.soulseek.doubtfulFolder.resolvingSymlinksInPath() }

    private func isDownload(_ path: String) -> Bool { path.hasPrefix(cacheURL.path + "/") || path.hasPrefix(doubtfulURL.path + "/") }

    private var libraryURLs: [URL] { settings.libraryFolders.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() } }

    private func origin(of path: String) -> FileOrigin {
        if isDownload(path) { return .inbox }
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
                guard case .ready(_, .inbox) = entry.state, entry.replaces == nil else { continue }
                for other in playlists where available.contains(other.id) {
                    guard let target = other.openEntries.first(where: { !$0.songIDs.isDisjoint(with: entry.songIDs) }) else { continue }
                    update(other.id, target.id) { $0.state = entry.state }
                    update(blocked.id, entry.id) { $0.state = .missing }
                    break
                }
            }
        }
    }

    /// Un morceau rangé pour une playlist sert aussi aux autres.
    private func propagateDuplicates() {
        applyExclusions()
        var filed: [String: URL] = [:]
        for playlist in playlists {
            guard let folder = playlist.destination?.resolve() else { continue }
            for entry in playlist.entries {
                if case .done(let name) = entry.state {
                    for id in entry.songIDs { filed[id] = folder.appendingPathComponent(name) }
                }
            }
        }
        for p in playlists.indices {
            let held = playlists[p].heldIDs
            let own = (playlists[p].destination?.resolve()?.path).map { $0 + "/" }
            for e in playlists[p].entries.indices where playlists[p].entries[e].exclusion == nil && playlists[p].entries[e].replaces == nil
                && !held.contains(playlists[p].entries[e].id) {
                switch playlists[p].entries[e].state {
                case .missing, .review: break
                default: continue
                }
                guard let path = playlists[p].entries[e].songIDs.lazy.compactMap({ filed[$0] }).first?.path else { continue }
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
                if case .done(let name) = entry.state { name } else { entry.replaces }
            })
            let root = folder.standardizedFileURL.path + "/"
            let present = await index.candidates(in: [folder], origin: .inbox).ready
                .filter { !claimed.contains(String($0.path.dropFirst(root.count))) }
            // Un morceau écarté peut déjà être dans le dossier : autant le montrer.
            let held = playlist.heldIDs
            let open = playlist.entries.filter { $0.state.isOpen && $0.replaces == nil && !held.contains($0.id) }.map { (key: $0.id, entry: $0) }
            guard !present.isEmpty, !open.isEmpty else { continue }
            let matches = await Task.detached { TrackMatcher().match(open, with: present) }.value
            for match in matches where match.verdict == .certain && match.candidate.path.hasPrefix(root) {
                update(playlist.id, match.entryKey) {
                    if $0.state.isOpen { $0.state = .done(fileName: String(match.candidate.path.dropFirst(root.count))) }
                }
            }
            guard playlist.prefersExtended == true else { continue }
            let found = Set(matches.filter { $0.verdict == .certain }.map(\.entryKey))
            let long = open.filter { !found.contains($0.key) && !Track.isExtended($0.entry.track.title) }.map { item in
                var entry = item.entry
                entry.track = entry.track.extended
                return (key: item.key, entry: entry)
            }
            let longFiles = present.filter { Track.isExtended(($0.path as NSString).lastPathComponent) }
            guard !long.isEmpty, !longFiles.isEmpty else { continue }
            let longMatches = await Task.detached { TrackMatcher().match(long, with: longFiles) }.value
            for match in longMatches where match.verdict == .certain && match.candidate.path.hasPrefix(root) {
                update(playlist.id, match.entryKey) {
                    guard $0.state.isOpen else { return }
                    $0.state = .done(fileName: String(match.candidate.path.dropFirst(root.count)))
                    $0.isExtended = true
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
            playlist.openEntries.map { (key: "\(playlist.id)\n\($0.id)", entry: $0) }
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
            guard !deniedIDs.contains(playlist.id), let destination = playlist.destination, let folder = destination.resolve() else { continue }
            let held = playlist.heldIDs
            for entry in playlist.entries where entry.exclusion == nil && !held.contains(entry.id) {
                guard case .ready(let path, let origin) = entry.state, Self.volumeIsMounted(path) else { continue }
                update(playlist.id, entry.id) { $0.state = .processing(path: path, origin: origin) }
                let state: TrackState, trashed = TrashedFile()
                // Le cache ne garde jamais un morceau rangé.
                let isDownload = isDownload(path)
                let trashes = origin == .inbox && (settings.trashOriginals || isDownload)
                let old = entry.replaces.map { folder.appendingPathComponent($0) }
                let rebuilds = old?.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path
                // Les téléchargements et le dossier surveillé suivent le format et la qualité choisis ; les fichiers venus d'ailleurs restent tels quels.
                let rules = origin == .inbox || rebuilds ? settings.soulseek.conversionRules : ConversionRules()
                let label = "\(entry.track.artist) – \(entry.track.title)"
                do {
                    let name = try await filer.file(URL(fileURLWithPath: path), track: entry.filedTrack, into: folder,
                                                    trashOriginal: trashes, permanently: isDownload,
                                                    rules: rules, replacing: old) { [log] text in
                        Task { @MainActor in log.info("\(label) : \(text)") }
                    } trashed: { trashed.url = $0 }
                    hasFiled = true
                    log.info("Rangé : \(name)")
                    state = .done(fileName: name)
                } catch {
                    log.error("\(label) : rangement impossible. \(Self.describe(error))")
                    // Clé débranchée en pleine copie : on reprendra à son retour.
                    state = destination.resolve() == nil ? .ready(path: path, origin: origin)
                        : .failed(path: path, origin: origin, message: Self.describe(error))
                }
                let changed = self.playlist(playlist.id)?.destination != destination
                update(playlist.id, entry.id) {
                    if changed, case .done(let name) = state {
                        // Le dossier a changé pendant la copie : le morceau suit.
                        $0.state = .ready(path: folder.appendingPathComponent(name).path, origin: .library)
                        $0.replaces = nil
                    } else {
                        $0.state = state
                    }
                    if case .done = $0.state {
                        $0.replaces = nil
                        $0.notFoundAt = nil
                        $0.report = nil
                    }
                }
                if case .done = state { inspect([EntryKey(playlist: playlist.id, entry: entry.id)]) }
                if case .done(let name) = state, !changed, let oldName = entry.replaces, let url = trashed.url {
                    let key = EntryKey(playlist: playlist.id, entry: entry.id)
                    offerUndo("« \(entry.track.title) » remplacé") { [weak self] in
                        self?.undoReplacement(key, trashed: url, old: oldName, new: name, report: entry.report, in: folder)
                    }
                }
                freeSpace[playlist.id] = Self.freeSpace(at: folder)
                propagateDuplicates()
                save()
                return true
            }
        }
        return false
    }

    private func update(_ playlistID: String, _ entryID: String, _ change: (inout TrackEntry) -> Void) {
        // Une fusion peut avoir changé l'identifiant principal du morceau pendant une copie.
        guard let p = playlists.firstIndex(where: { $0.id == playlistID }),
              let e = playlists[p].entries.firstIndex(where: { $0.id == entryID })
                ?? playlists[p].entries.firstIndex(where: { $0.songIDs.contains(entryID) }) else { return }
        change(&playlists[p].entries[e])
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? URLError {
            return error.code == .notConnectedToInternet ? "Pas de connexion Internet." : "Connexion impossible. Réessaie dans un instant."
        }
        return error.localizedDescription
    }

    // MARK: - Soulseek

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
        log.info("Démarrage de slskd")
        do {
            if s.sharesBuffer {
                let folder = URL(fileURLWithPath: s.bufferFolder), count = s.bufferCount
                let added = try await Task.detached { try ShareBuffer.fill(folder, minimum: count) }.value
                if added > 0 { log.info("Dossier tampon : \(added) fichiers ajoutés") }
            }
            try writeSlskdConfig()
            try slskdManager.start()
            try await slskdManager.waitForLogin()
            await downloads.engineStarted()
            slskdStatus = .running
            log.info("Connecté à Soulseek")
            if writtenShares.isEmpty { log.info("Aucun dossier partagé : certains utilisateurs refusent d'envoyer leurs fichiers") }
            // Une clé a pu être branchée ou retirée pendant le démarrage.
            refreshShares()
            if s.autoDownload { downloadMissing() }
            retryNotFound()
        } catch {
            log.error(Self.describe(error))
            slskdStatus = .error(Self.describe(error))
        }
    }

    func stopSlskd() {
        downloads.engineStopped()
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
        guard settings.soulseek.enabled, slskdStatus == .running, let playlist = playlist(playlistID),
              entry.exclusion == nil, !playlist.heldIDs.contains(entry.id) else { return }
        downloads.add(entry, extended: playlist.prefersExtended == true)
    }

    /// Annule un téléchargement, et renonce à le relancer chaque jour.
    func cancelDownload(_ id: String) {
        downloads.cancel(id)
        for p in playlists.indices {
            for e in playlists[p].entries.indices where playlists[p].entries[e].id == id {
                playlists[p].entries[e].notFoundAt = nil
                if playlists[p].entries[e].state.isFiled { playlists[p].entries[e].replaces = nil }
            }
        }
        save()
    }

    func cancelAllDownloads() { for item in downloads.items where !item.isFinished { cancelDownload(item.id) } }

    private func markNotFound(_ id: String, keepsDate: Bool = false) {
        for p in playlists.indices {
            for e in playlists[p].entries.indices where playlists[p].entries[e].id == id && playlists[p].entries[e].state == .missing {
                if !keepsDate || playlists[p].entries[e].notFoundAt == nil { playlists[p].entries[e].notFoundAt = Date() }
            }
        }
        save()
    }

    /// Cherche à nouveau les introuvables d'hier : ce ne sont pas toujours les mêmes utilisateurs qui sont connectés.
    private func retryNotFound() {
        guard settings.soulseek.retriesDaily, slskdStatus == .running else { return }
        var count = 0
        for playlist in playlists {
            for entry in playlist.openEntries where entry.state == .missing {
                guard let date = entry.notFoundAt, Date().timeIntervalSince(date) > 86_400, downloads[entry.id]?.isFinished != false else { continue }
                // Un nouvel essai par jour, même si l'app est quittée avant la fin.
                update(playlist.id, entry.id) { $0.notFoundAt = Date() }
                downloadTrack(entry, in: playlist.id)
                count += 1
            }
        }
        guard count > 0 else { return }
        log.info("Nouvel essai quotidien : \(count) introuvables")
        save()
    }

    func setPrefersExtended(_ isOn: Bool, for id: String) {
        guard let position = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[position].prefersExtended = isOn ? true : nil
        save()
    }

    func block(_ username: String) {
        guard !settings.soulseek.blockedUsers.contains(username) else { return }
        settings.soulseek.blockedUsers.append(username)
        log.info("Utilisateur bloqué : \(username)")
        downloads.drop(username)
    }

    /// La recherche manuelle à ouvrir pour un téléchargement, si son morceau manque toujours.
    func search(for item: DownloadItem) -> ManualSearch? {
        for playlist in playlists {
            if let entry = playlist.openEntries.first(where: { $0.id == item.id }) { return ManualSearch(entry: entry, playlistID: playlist.id) }
        }
        return nil
    }

    /// Télécharge le fichier choisi dans la recherche manuelle.
    func download(_ hit: SoulseekHit, for search: ManualSearch) {
        guard slskdStatus == .running,
              let entry = playlist(search.playlistID)?.entries.first(where: { $0.id == search.entry.id }), entry.exclusion == nil else { return }
        switch entry.state {
        case .done(let name): update(search.playlistID, entry.id) { $0.replaces = name }
        case .processing, .ready: return
        // Le fichier proposé jusqu'ici ne convenait pas.
        case .review, .failed: reject(entry, in: search.playlistID, isRefusal: false)
        case .missing: break
        }
        downloads.add(entry, choosing: hit)
    }

    private func downloadMissing() {
        guard slskdStatus == .running else { return }
        for playlist in playlists {
            for entry in playlist.openEntries where entry.state == .missing && delivered[entry.id] == nil
                && autoRequested.insert(entry.id).inserted {
                downloadTrack(entry, in: playlist.id)
            }
        }
    }

    // MARK: - Volumes et surveillance

    private func refreshVolumes() {
        mountRevision += 1
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsInternalKey, .volumeIsReadOnlyKey, .volumeIsLocalKey]
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
        var writable: [ExternalVolume] = [], readOnly: [ExternalVolume] = []
        for url in mounted {
            guard url.path.hasPrefix("/Volumes/"), let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsInternal != true, values.volumeIsLocal == true else { continue }
            let volume = ExternalVolume(url: url, name: values.volumeName ?? url.lastPathComponent)
            if values.volumeIsReadOnly == true { readOnly.append(volume) } else { writable.append(volume) }
        }
        volumes = writable
        readOnlyVolumes = readOnly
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
            blacklist = saved.blacklist ?? []
            backups.load(saved.backups ?? [])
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
            try JSONEncoder().encode(SavedState(playlists: playlists, settings: settings, blacklist: blacklist, backups: backups.backups)).write(to: stateFile, options: .atomic)
        } catch {
            alert = "Sauvegarde impossible : \(error.localizedDescription)"
        }
    }
}

/// Reçoit l'emplacement dans la corbeille, écrit une seule fois avant la fin du rangement.
private final class TrashedFile: @unchecked Sendable { var url: URL? }

extension TrackState {
    var path: String? {
        switch self {
        case .review(let path, _, _), .ready(let path, _), .processing(let path, _), .failed(let path, _, _): path
        case .missing, .done: nil
        }
    }

    var isFiled: Bool { if case .done = self { true } else { false } }

    /// Encore à la recherche d'un fichier.
    var isOpen: Bool {
        switch self {
        case .missing, .review: true
        default: false
        }
    }
}

extension Playlist {
    /// Morceaux qui cherchent un fichier, sauf ceux en attente d'un choix sur un doublon.
    var openEntries: [TrackEntry] {
        let held = heldIDs
        return entries.filter { $0.exclusion == nil && $0.replaces == nil && $0.state.isOpen && !held.contains($0.id) }
    }
}

struct SyncReport: Equatable {
    var newIDs: Set<String> = []
    var failures: [String] = []

    var summary: String {
        switch newIDs.count {
        case 0: "Aucun nouveau morceau"
        case 1: "1 nouveau morceau"
        default: "\(newIDs.count) nouveaux morceaux"
        }
    }
}

enum SlskdStatus: Equatable {
    case stopped
    case notInstalled
    case installing(String)
    case starting
    case running
    case error(String)
}
