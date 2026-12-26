import AVFoundation
import CratePrepCore
import Foundation
import Observation

struct DownloadItem: Identifiable {
    enum Phase: Equatable {
        /// Attend son tour pour la recherche.
        case queued
        case searching
        /// Trouvé, attend son tour pour le téléchargement.
        case found
        /// Demandé à l'utilisateur, ou dans sa file d'attente.
        case waiting
        case downloading
        case done
        case failed(String)
    }

    /// Identifiant du morceau dans la playlist.
    var id: String
    var track: Track
    var phase = Phase.queued
    /// Change à chaque relance, pour ignorer les réponses d'un essai abandonné.
    var run = UUID()
    var query = 0
    /// Fichiers trouvés, le meilleur d'abord ; `source` est celui en cours.
    var sources: [SlskdPicker.Scored] = []
    var source = 0
    var transfer: SlskdTransfer?
    var requestedAt = Date()
    /// La demande est partie, slskd n'a pas encore répondu.
    var isRequesting = false
    var lastFailure: String?
    var completedAt: Date?
    /// Fichier choisi dans la recherche manuelle : aucun autre n'est essayé à sa place.
    var isChosen = false
    /// Faux « sans perte » gardé au cas où personne n'aurait mieux.
    var fallback: Fallback?

    /// La playlist préfère les versions longues.
    var wantsExtended = false
    /// Qui a envoyé le fichier obtenu.
    var sender: String?
    /// Le fichier obtenu est une version longue.
    var gotExtended = false
    /// Le fichier obtenu est un faux « sans perte ».
    var gotFake = false
    /// Tailles des fichiers déjà refusés pour ce morceau.
    var refused: Set<Int64> = []
    /// Fichiers incertains, proposés à l'utilisateur si aucune recherche ne donne mieux.
    var doubtful: [SlskdPicker.Scored] = []

    /// Recherches à essayer dans l'ordre.
    var queries: [(text: String, extended: Bool, broad: Bool)] {
        let long = wantsExtended ? SoulseekQuery.extended(for: track).map { [($0, true, false)] } ?? [] : []
        return long + SoulseekQuery.variants(for: track).map { ($0, false, false) }
            + SoulseekQuery.fallbacks(for: track).map { ($0, false, true) }
    }

    /// Le fichier en cours est une version longue.
    var isExtendedSource: Bool {
        if isChosen { return current.map { Track.isExtended($0.file.displayName) } == true && !Track.isExtended(track.title) }
        return queries.indices.contains(query) && queries[query].extended
    }

    struct Fallback {
        var file: URL
        var isExtended: Bool
        var username: String?
        var doubt: String
    }

    var current: SlskdPicker.Scored? { sources.indices.contains(source) ? sources[source] : nil }
    var name: String { "\(track.artist) – \(track.title)" }
    var size: Int64 { transfer?.size ?? current?.file.size ?? 0 }
    var bytes: Int64 { phase == .done ? size : transfer?.bytesTransferred ?? 0 }
    var speed: Double { phase == .downloading ? transfer?.averageSpeed ?? 0 : 0 }
    var fraction: Double { size > 0 ? min(1, Double(bytes) / Double(size)) : 0 }

    /// Le même morceau, à reprendre depuis le début.
    var restarted: DownloadItem {
        var item = DownloadItem(id: id, track: track, wantsExtended: wantsExtended)
        item.refused = refused
        if isChosen {
            item.isChosen = true
            item.sources = sources
            item.phase = .found
        }
        return item
    }

    var isTransferring: Bool { phase == .waiting || phase == .downloading }
    var isFinished: Bool {
        switch phase {
        case .done, .failed: true
        default: false
        }
    }
}

/// File des recherches et téléchargements Soulseek, dans les limites choisies dans les réglages.
@MainActor @Observable
final class DownloadCenter {
    private(set) var items: [DownloadItem] = []
    /// `false` quand slskd a perdu le serveur Soulseek : rien n'est lancé en attendant.
    private(set) var isOnline = true

    @ObservationIgnored var settings = SoulseekSettings()
    /// Appelé avec le téléchargement terminé, son fichier et ce qui fait douter de sa qualité.
    @ObservationIgnored var onFinish: (DownloadItem, URL, String?) -> Void = { _, _, _ in }
    /// Appelé quand un morceau est abandonné.
    @ObservationIgnored var onFailure: (DownloadItem) -> Void = { _ in }
    @ObservationIgnored private let client = SlskdClient()
    @ObservationIgnored private let connection: SlskdConnection
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored private var isEngineReady = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var searchGate = LaunchGate()
    @ObservationIgnored private var downloadGate = LaunchGate()
    @ObservationIgnored private let queueFile: URL
    @ObservationIgnored private var savedQueue: [QueuedDownload] = []

    init(connection: SlskdConnection, log: ActivityLog, folder: URL) {
        self.connection = connection
        queueFile = folder.appendingPathComponent("queue.json")
        self.log = log
    }

    subscript(id: String) -> DownloadItem? { items.first { $0.id == id } }
    var activeCount: Int { items.filter { !$0.isFinished }.count }
    var totalSpeed: Double { items.reduce(0) { $0 + $1.speed } }

    // MARK: - File gardée entre deux lancements

    private struct QueuedDownload: Codable, Equatable {
        var id: String
        var track: Track
        /// Fichier choisi à la main.
        var chosen: SlskdPicker.Scored?
        var failure: String?
        var wantsExtended: Bool?
        var refused: Set<Int64>?
    }

    /// Reprend la file de la dernière fois, sans les morceaux qui ne manquent plus.
    func restore(where isWanted: (String) -> Bool) {
        guard let data = try? Data(contentsOf: queueFile), let queue = try? JSONDecoder().decode([QueuedDownload].self, from: data) else { return }
        savedQueue = queue
        for saved in queue where isWanted(saved.id) && self[saved.id] == nil {
            var item = DownloadItem(id: saved.id, track: saved.track, wantsExtended: saved.wantsExtended == true)
            item.refused = saved.refused ?? []
            if let chosen = saved.chosen {
                item.isChosen = true
                item.sources = [chosen]
                item.phase = .found
            }
            if let failure = saved.failure { item.phase = .failed(failure) }
            items.append(item)
        }
        if activeCount > 0 { log.info("File reprise : \(activeCount) téléchargements") }
        saveQueue()
    }

    private func saveQueue() {
        let queue = items.filter { $0.phase != .done }.map {
            QueuedDownload(id: $0.id, track: $0.track, chosen: $0.isChosen ? $0.current : nil, failure: $0.failure,
                           wantsExtended: $0.wantsExtended ? true : nil, refused: $0.refused.isEmpty ? nil : $0.refused)
        }
        guard queue != savedQueue else { return }
        savedQueue = queue
        do { try JSONEncoder().encode(queue).write(to: queueFile, options: .atomic) } catch {
            log.warning("File non sauvegardée : \(error.localizedDescription)")
        }
    }

    // MARK: - Actions

    func add(_ entry: TrackEntry, extended: Bool = false) {
        if let existing = self[entry.id] {
            guard existing.isFinished else { return }
            items.removeAll { $0.id == entry.id }
        }
        var item = DownloadItem(id: entry.id, track: entry.track, wantsExtended: extended)
        item.refused = entry.refusedSizes ?? []
        items.append(item)
        saveQueue()
        startLoop()
    }

    /// Télécharge un fichier précis, à la place de ce qui était prévu pour ce morceau.
    func add(_ entry: TrackEntry, choosing hit: SoulseekHit) {
        if let existing = self[entry.id] {
            items.removeAll { $0.id == entry.id }
            if !existing.isFinished { discard(existing) }
        }
        var item = DownloadItem(id: entry.id, track: entry.track)
        item.isChosen = true
        item.sources = [hit.source]
        item.phase = .found
        // Demandé à la main : il passe devant la file automatique.
        items.insert(item, at: 0)
        saveQueue()
        startLoop()
    }

    func retry(_ id: String) {
        guard let item = self[id], item.isFinished else { return }
        update(id) { $0 = item.restarted }
        saveQueue()
        startLoop()
    }

    func cancel(_ id: String) {
        guard let item = self[id] else { return }
        items.removeAll { $0.id == id }
        saveQueue()
        guard !item.isFinished else { return }
        log.info("Annulé : \(item.name)")
        discard(item)
    }

    /// Abandonne ce qui vient de cet utilisateur et passe aux autres.
    func drop(_ username: String) {
        for item in items where !item.isFinished {
            let wasCurrent = item.current?.username == username
            update(item.id) {
                let kept = $0.sources.enumerated().filter { $0.offset <= item.source || $0.element.username != username }
                $0.sources = kept.map(\.element)
            }
            // Un transfert terminé, en cours de contrôle, va à son terme.
            guard wasCurrent, item.phase == .found || (item.isTransferring && item.transfer?.isSucceeded != true) else { continue }
            discard(item)
            update(item.id) { $0.run = UUID() }
            if let current = self[item.id] { nextSource(current, reason: "utilisateur bloqué") }
        }
    }

    func cancelAll() { for item in items where !item.isFinished { cancel(item.id) } }
    func clearFinished() {
        items.removeAll(where: \.isFinished)
        saveQueue()
    }

    // MARK: - Moteur

    func engineStarted() async {
        // Restes d'une session précédente : l'app ne les suit plus.
        let leftovers = (try? await client.downloads(connection: connection)) ?? []
        for transfer in leftovers { await client.removeDownload(transfer, connection: connection) }
        sweepIncomplete()
        isEngineReady = true
        isOnline = true
        startLoop()
    }

    /// Ce qui était en cours reprendra au prochain démarrage.
    func engineStopped() {
        isEngineReady = false
        loop?.cancel()
        loop = nil
        for item in items where !item.isFinished {
            update(item.id) { $0 = item.restarted }
        }
    }

    private func startLoop() {
        guard loop == nil, isEngineReady, activeCount > 0 else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled, let self, self.activeCount > 0 {
                await self.tick()
                self.saveQueue()
                try? await Task.sleep(for: .seconds(1))
            }
            if !Task.isCancelled {
                self?.loop = nil
                self?.sweepIncomplete()
            }
        }
    }

    /// slskd garde les morceaux de fichiers abandonnés : ils s'effacent quand plus rien n'est en cours.
    private func sweepIncomplete() {
        let swept = AudioScanner.sweep(settings.incompleteFolder, olderThan: 0)
        if swept.count > 0 { log.info("Cache : \(swept.count) fichiers incomplets effacés (\(swept.bytes.formatted(.byteCount(style: .file))))") }
    }

    private func tick() async {
        await refreshTransfers()
        guard !Task.isCancelled else { return }
        let online = await client.isLoggedIn(connection: connection)
        guard !Task.isCancelled else { return }
        if online != isOnline {
            isOnline = online
            if online { log.info("Reconnecté au serveur Soulseek") } else { log.warning("Serveur Soulseek déconnecté, la file attend son retour") }
        }
        guard online else { return }

        if let next = items.first(where: { $0.phase == .found }),
           downloadGate.start(active: items.filter(\.isTransferring).count, limit: settings.maxDownloads, cooldown: settings.cooldown) {
            update(next.id) {
                $0.phase = .waiting
                $0.isRequesting = true
                $0.requestedAt = Date()
            }
            Task { await request(next) }
        }
        // Inutile de chercher bien avant de pouvoir télécharger : les résultats seraient périmés.
        let ahead = items.filter { $0.phase == .found }.count
        if ahead < settings.maxDownloads, let next = items.first(where: { $0.phase == .queued }),
           searchGate.start(active: items.filter { $0.phase == .searching }.count, limit: settings.maxSearches, cooldown: settings.cooldown) {
            update(next.id) { $0.phase = .searching }
            Task { await search(next) }
        }
    }

    // MARK: - Recherche

    /// Recherche lancée à la main, hors de la file. `progress` reçoit le nombre de fichiers déjà trouvés.
    func manualSearch(_ query: String, progress: (Int) -> Void) async throws -> [SlskdPeerResponse] {
        log.info("Recherche manuelle « \(query) »")
        let client = client, connection = connection
        let id = try await client.search(query, connection: connection)
        // Hors de cette tâche : la recherche est aussi effacée quand la fenêtre se ferme.
        defer { Task.detached { await client.deleteSearch(id, connection: connection) } }
        for _ in 0..<60 {
            try await Task.sleep(for: .seconds(1))
            let state = try await client.searchResults(id, includeResponses: false, connection: connection)
            progress(state.fileCount ?? 0)
            if state.isCompleted { break }
        }
        return try await client.searchResults(id, connection: connection).responses ?? []
    }

    private func search(_ item: DownloadItem) async {
        let queries = item.queries
        let (query, extended, broad) = queries[min(item.query, queries.count - 1)]
        log.info("Recherche « \(query) »")
        do {
            let id = try await client.search(query, connection: connection)
            var results = 0
            // La recherche se termine d'elle-même ; au-delà d'une minute, on prend ce qui est arrivé.
            for _ in 0..<30 {
                try await Task.sleep(for: .seconds(2))
                guard isCurrent(item) else { return await client.deleteSearch(id, connection: connection) }
                if try await client.searchResults(id, includeResponses: false, connection: connection).isCompleted { break }
            }
            let responses = try await client.searchResults(id, connection: connection).responses ?? []
            await client.deleteSearch(id, connection: connection)
            guard isCurrent(item) else { return }
            results = responses.reduce(0) { $0 + ($1.files?.count ?? 0) }
            let preferences = settings
            let ranked = await Task.detached(priority: .userInitiated) {
                SlskdPicker.ranked(from: responses, track: item.track, preferences: preferences, extended: extended, broad: broad, refused: item.refused)
            }.value
            guard isCurrent(item) else { return }
            let sources = Array(ranked.filter { $0.doubt == nil }.prefix(settings.maxSources))
            let doubtful = item.doubtful + ranked.filter { $0.doubt != nil }
            if !sources.isEmpty {
                log.info("\(item.name) : \(results) fichiers chez \(responses.count) utilisateurs, \(sources.count) retenus")
                update(item.id) { $0.sources = sources; $0.phase = .found }
            } else if item.query + 1 < queries.count {
                log.info("\(item.name) : rien d'utilisable parmi \(results) fichiers, \(extended ? "pas de version longue" : "nouvel essai avec « \(queries[item.query + 1].text) »")")
                update(item.id) { $0.query += 1; $0.phase = .queued; $0.doubtful = doubtful }
            } else if !doubtful.isEmpty {
                let proposals = Array(SlskdPicker.best(doubtful).prefix(settings.maxSources))
                log.info("\(item.name) : rien de sûr, le fichier le plus proche sera à vérifier (\(proposals[0].doubt ?? ""))")
                update(item.id) { $0.sources = proposals; $0.phase = .found }
            } else {
                fail(item, results == 0 ? "Aucun résultat" : "\(results) fichiers trouvés, aucun ne convient (version, format, débit, durée ou artiste)")
            }
        } catch {
            guard isCurrent(item) else { return }
            if await !client.isLoggedIn(connection: connection), isCurrent(item) {
                log.warning("\(item.name) : recherche interrompue par une coupure, elle sera relancée")
                update(item.id) { $0.phase = .queued }
            } else if isCurrent(item) {
                fail(item, "Recherche impossible : \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Téléchargement

    private func request(_ item: DownloadItem) async {
        guard let pick = item.current else { return fail(item, "Aucune source") }
        log.info("Demande à \(pick.username) : \(pick.file.displayName)")
        let file = SlskdDownloadRequest(filename: pick.file.filename, size: pick.file.size)
        do {
            try await client.download(username: pick.username, files: [file], connection: connection)
            guard isCurrent(item) else { return discard(item) }
            update(item.id) { $0.isRequesting = false; $0.requestedAt = Date() }
        } catch {
            guard isCurrent(item) else { return discard(item) }
            if await !client.isLoggedIn(connection: connection) {
                guard isCurrent(item) else { return }
                log.warning("\(item.name) : demande interrompue par une coupure, elle sera relancée")
                update(item.id) { $0.phase = .found; $0.isRequesting = false }
            } else if isCurrent(item) {
                nextSource(item, reason: error.localizedDescription)
            }
        }
    }

    private func refreshTransfers() async {
        guard items.contains(where: \.isTransferring) else { return }
        let transfers: [SlskdTransfer]
        do { transfers = try await client.downloads(connection: connection) } catch {
            if !Task.isCancelled { log.warning("État des téléchargements illisible : \(error.localizedDescription)") }
            return
        }
        guard !Task.isCancelled else { return }
        for item in items where item.isTransferring && !item.isRequesting {
            let matches = transfers.filter { Self.isTransfer($0, of: item) }
            guard let transfer = matches.first(where: { !$0.isCompleted }) ?? matches.last else {
                // La liste a pu être lue juste avant l'arrivée de la demande.
                if Date().timeIntervalSince(item.requestedAt) > 15 { nextSource(item, reason: "transfert disparu") }
                continue
            }
            if transfer.isSucceeded {
                finish(item, transfer)
            } else if transfer.isCompleted {
                Task { await client.removeDownload(transfer, connection: connection) }
                nextSource(item, reason: transfer.failureReason)
            } else if transfer.isInProgress {
                if item.phase != .downloading { log.info("\(item.name) : téléchargement depuis \(transfer.username)") }
                update(item.id) { $0.phase = .downloading; $0.transfer = transfer }
            } else if Date().timeIntervalSince(item.requestedAt) > Double(settings.queueTimeout) * 60 {
                Task { await client.removeDownload(transfer, connection: connection) }
                nextSource(item, reason: "toujours en file d'attente après \(settings.queueTimeout) min")
            } else {
                update(item.id) { $0.phase = .waiting; $0.transfer = transfer }
            }
        }
    }

    private func finish(_ item: DownloadItem, _ transfer: SlskdTransfer) {
        guard let file = Self.localFile(for: transfer, in: settings.finishedFolder) else {
            // slskd déplace le fichier juste après la fin du transfert.
            guard let date = item.completedAt else { return update(item.id) { $0.completedAt = Date(); $0.transfer = transfer } }
            if Date().timeIntervalSince(date) > 20 { fail(item, "Fichier terminé mais introuvable dans le cache") }
            return
        }
        Task { await client.removeDownload(transfer, connection: connection) }
        // Le transfert n'est plus suivi pendant le contrôle.
        update(item.id) { $0.isRequesting = true; $0.transfer = transfer }
        log.info("Terminé : \(file.lastPathComponent) (\(item.size.formatted(.byteCount(style: .file))))")
        let checksFakes = settings.rejectsFakes
        guard checksFakes || item.current?.doubt != nil else { return deliver(item, file, doubt: nil, extended: item.isExtendedSource) }
        Task {
            // Le dossier des téléchargements terminés est rangé automatiquement : le fichier en sort le temps du contrôle.
            let folder = settings.doubtfulFolder.appendingPathComponent(UUID().uuidString), manager = FileManager.default
            let aside = folder.appendingPathComponent(file.lastPathComponent)
            guard (try? manager.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                  (try? manager.moveItem(at: file, to: aside)) != nil else { return deliver(item, file, doubt: nil, extended: item.isExtendedSource) }
            let (doubt, length) = await Task.detached(priority: .utility) {
                (checksFakes ? SpectrumCheck.fakeLossless(aside) : nil, Self.length(of: aside))
            }.value
            guard let current = self[item.id], current.run == item.run else {
                try? manager.removeItem(at: folder)
                return
            }
            var question = current.current?.doubt
            if question == "Durée inconnue", length != nil, current.track.duration != nil {
                // Le fichier est là : sa vraie durée lève le doute, ou le précise.
                question = SlskdPicker.lengthDoubt(length, for: current.track)
                if let length, let wanted = current.track.duration, abs(length - wanted) > 30 {
                    try? manager.removeItem(at: folder)
                    return nextSource(current, reason: question ?? "durée différente")
                }
            }
            if doubt == nil, let question {
                if let fallback = current.fallback { try? manager.removeItem(at: fallback.file.deletingLastPathComponent()) }
                return deliver(current, aside, doubt: question, extended: current.isExtendedSource)
            }
            guard let doubt else {
                if let fallback = current.fallback { try? manager.removeItem(at: fallback.file.deletingLastPathComponent()) }
                // Rien à signaler : il retourne dans le dossier rangé automatiquement.
                try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard (try? manager.moveItem(at: aside, to: file)) != nil else { return fail(current, "Fichier impossible à déplacer dans le cache") }
                try? manager.removeItem(at: folder)
                return deliver(current, file, doubt: nil, extended: current.isExtendedSource)
            }
            let reason = "faux sans perte probable, \(doubt)" + (question.map { ". \($0)" } ?? "")
            if current.isChosen { return deliver(current, aside, doubt: reason, extended: current.isExtendedSource, isFake: true) }
            // Le premier trouvé suffit comme solution de secours.
            if current.fallback == nil {
                update(item.id) { $0.fallback = .init(file: aside, isExtended: current.isExtendedSource, username: current.current?.username, doubt: reason) }
            } else {
                try? manager.removeItem(at: folder)
            }
            if let updated = self[item.id] { nextSource(updated, reason: reason) }
        }
    }

    private func deliver(_ item: DownloadItem, _ file: URL, doubt: String?, extended: Bool, sender: String? = nil, isFake: Bool = false) {
        guard isCurrent(item) else { return }
        update(item.id) { $0.phase = .done; $0.isRequesting = false; $0.fallback = nil; $0.gotExtended = extended; $0.gotFake = isFake; $0.sender = sender ?? $0.current?.username }
        saveQueue()
        if let doubt { log.warning("\(item.name) : \(doubt)") }
        onFinish(self[item.id] ?? item, file, doubt)
    }

    /// Fichiers mis de côté, à ne pas effacer.
    var heldFiles: [String] { items.compactMap { $0.fallback?.file.path } }
    /// Un contrôle est en cours : ses fichiers ne sont encore à personne.
    var isBusy: Bool { items.contains(where: \.isRequesting) }

    private func nextSource(_ item: DownloadItem, reason: String) {
        log.warning("\(item.name) : échec chez \(item.current?.username ?? "?"), \(reason)")
        // Pas de version longue utilisable : la version courte fait l'affaire.
        if item.source + 1 >= item.sources.count, item.isExtendedSource, !item.isChosen {
            return update(item.id) {
                $0.query += 1
                $0.source = 0
                $0.sources = []
                $0.phase = .queued
                $0.transfer = nil
                $0.isRequesting = false
                $0.completedAt = nil
            }
        }
        guard item.source + 1 < item.sources.count else { return fail(item, reason.prefix(1).uppercased() + reason.dropFirst()) }
        update(item.id) {
            $0.source += 1
            $0.phase = .found
            $0.transfer = nil
            $0.isRequesting = false
            $0.lastFailure = reason
            $0.completedAt = nil
        }
    }

    private func fail(_ item: DownloadItem, _ message: String) {
        if let fallback = self[item.id]?.fallback {
            log.info("\(item.name) : personne n'a mieux, le faux sans perte est proposé")
            return deliver(item, fallback.file, doubt: fallback.doubt, extended: fallback.isExtended, sender: fallback.username, isFake: true)
        }
        log.error("\(item.name) : abandon. \(message)")
        update(item.id) { $0.phase = .failed(message); $0.isRequesting = false }
        onFailure(item)
    }

    /// Retire de slskd un transfert abandonné.
    private func discard(_ item: DownloadItem) {
        guard item.current != nil else { return }
        Task {
            let transfers = (try? await client.downloads(connection: connection)) ?? []
            for transfer in transfers where Self.isTransfer(transfer, of: item) {
                await client.removeDownload(transfer, connection: connection)
            }
        }
    }

    // MARK: - Outils

    private func isCurrent(_ item: DownloadItem) -> Bool { self[item.id]?.run == item.run }

    private func update(_ id: String, _ change: (inout DownloadItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private static func isTransfer(_ transfer: SlskdTransfer, of item: DownloadItem) -> Bool {
        transfer.username == item.current?.username && transfer.filename == item.current?.file.filename
    }

    private nonisolated static func length(of file: URL) -> Double? {
        guard let audio = try? AVAudioFile(forReading: file), audio.fileFormat.sampleRate > 0 else { return nil }
        return Double(audio.length) / audio.fileFormat.sampleRate
    }

    /// slskd nettoie le nom du fichier et le numérote s'il existe déjà : la taille départage.
    private static func localFile(for transfer: SlskdTransfer, in folder: URL) -> URL? {
        let name = transfer.filename.split(separator: "\\").last.map(String.init) ?? transfer.filename
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = AudioScanner.files(in: folder).compactMap { url -> (url: URL, date: Date)? in
            guard let values = try? url.resourceValues(forKeys: keys), Int64(values.fileSize ?? 0) == transfer.size else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.date > $1.date }
        return (files.first { $0.url.lastPathComponent == name } ?? files.first)?.url
    }
}

extension SoulseekSettings {
    var finishedFolder: URL { URL(fileURLWithPath: cacheFolder).appendingPathComponent("Soulseek terminés") }
    /// Téléchargements en cours de contrôle, ou soupçonnés d'être de faux « sans perte ».
    var doubtfulFolder: URL { URL(fileURLWithPath: cacheFolder).appendingPathComponent("Soulseek à contrôler") }
    var incompleteFolder: URL { URL(fileURLWithPath: cacheFolder).appendingPathComponent("Soulseek en cours") }
}
