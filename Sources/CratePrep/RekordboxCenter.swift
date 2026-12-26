import AppKit
import CratePrepCore
import Observation

/// Tient les playlists rekordbox de la clé à jour avec les dossiers liés, quand rekordbox est fermé.
@MainActor @Observable
final class RekordboxCenter {
    enum Phase: Equatable {
        case waitingForRekordbox
        case syncing
        case finished(added: Int, removed: Int, unreadable: Int)
        /// Trop de fichiers ont disparu d'un coup : l'utilisateur confirme.
        case asksRemoval(Int)
        case failed(String)
    }

    struct Job: Sendable {
        var id: String
        var link: RekordboxLink
        var folder: URL
        var volume: URL
        var volumeID: String
        /// Morceaux rangés, dans l'ordre de la playlist.
        var order: [(name: String, track: Track)]
        var canWatch: Bool
    }

    private struct Outcome {
        var result: RekordboxResult?
        var error: String?
        var isWaiting = false
        var isSettling = false
        var unreadable = 0
        var signature: Int?
        var unanalysed = 0
        var needs: AnalysisNeeds?
        var withdrawn: Set<String> = []
    }

    private(set) var phases: [String: Phase] = [:]
    /// Morceaux de la clé que rekordbox n'a pas encore analysés.
    private(set) var unanalysed: [String: Int] = [:]
    /// Ce que rekordbox doit encore analyser sur le Mac.
    private(set) var needs: [String: AnalysisNeeds] = [:]
    /// Fichiers du dossier que rekordbox a sortis de la playlist.
    private(set) var withdrawn: [String: Set<String>] = [:]
    private(set) var isSyncing = false
    /// Playlist que rekordbox est en train d'analyser, et ce qu'il reste.
    private(set) var analysing: (id: String, left: Int)?
    private(set) var analysisError: String?

    enum Permission { case off, later, now }
    @ObservationIgnored var canAnalyse: () -> Permission = { .off }
    /// Fichiers déjà proposés à rekordbox : un son qu'il ne sait pas analyser ne le rouvre pas sans fin.
    @ObservationIgnored private var attempted: Set<String> = []
    @ObservationIgnored private let attemptsFile: URL
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var automaticAnalysis: Task<Void, Never>?

    /// Les playlists liées dont la clé est branchée et libre ; `nil` s'il faut attendre.
    @ObservationIgnored var jobs: () -> [Job]? = { [] }
    @ObservationIgnored var onSync: (_ id: String, _ playlist: [String], _ volume: String, RekordboxResult) -> Void = { _, _, _, _ in }
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored private let backups: URL
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var wantsSync = false
    @ObservationIgnored private var watchers: [String: (folder: URL, watcher: FolderWatcher)] = [:]
    @ObservationIgnored private var allowsRemovals: Set<String> = []
    /// État des fichiers à la dernière synchronisation réussie : s'il n'a pas bougé, la clé n'est pas touchée.
    @ObservationIgnored private var signatures: [String: Int] = [:]

    init(log: ActivityLog, folder: URL) {
        self.log = log
        backups = folder.appendingPathComponent("Copies rekordbox")
        attemptsFile = folder.appendingPathComponent("analyses.json")
        if let data = try? Data(contentsOf: attemptsFile) { attempted = (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? [] }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, Self.isRekordbox(app) else { return }
            MainActor.assumeIsolated { self?.request() }
        }
    }

    private nonisolated static func isRekordbox(_ app: NSRunningApplication) -> Bool { app.bundleIdentifier?.hasPrefix("com.pioneerdj.rekordbox") == true }
    private nonisolated static var isRunning: Bool { NSWorkspace.shared.runningApplications.contains { isRekordbox($0) && !$0.isTerminated } }

    /// Regroupe les demandes rapprochées.
    func request(after delay: Duration = .seconds(3)) {
        wantsSync = true
        guard !isSyncing else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    /// Le lien vient de changer : la clé est relue même si aucun fichier n'a bougé.
    func linkChanged(_ id: String) {
        withdrawn[id] = nil
        signatures[id] = nil
        request(after: .zero)
    }

    func confirmRemoval(for id: String) {
        allowsRemovals.insert(id)
        signatures[id] = nil
        request(after: .zero)
    }

    func forget(_ id: String) {
        phases[id] = nil
        unanalysed[id] = nil
        needs[id] = nil
        withdrawn[id] = nil
        signatures[id] = nil
        allowsRemovals.remove(id)
        watchers[id] = nil
    }

    /// La surveillance d'un dossier ne doit pas retenir la clé.
    func releaseKeys() { watchers = [:] }

    /// Attend la fin de la synchronisation demandée.
    func syncNow() async {
        request(after: .zero)
        while isSyncing || wantsSync { try? await Task.sleep(for: .milliseconds(200)) }
    }

    private func sync() async {
        guard !isSyncing else { return }
        wantsSync = false
        guard let jobs = jobs() else { return request(after: .seconds(15)) }
        isSyncing = true
        watch(jobs)
        var isSettling = false
        for job in jobs {
            let old = phases[job.id], force = allowsRemovals.contains(job.id), signature = signatures[job.id]
            let copies = backups.appendingPathComponent(job.volumeID.replacingOccurrences(of: "/", with: "_"))
            if old == nil || old == .waitingForRekordbox { phases[job.id] = .syncing }
            let outcome = await Task.detached(priority: .utility) {
                var outcome = await Self.run(job, force: force, signature: signature, backups: copies)
                outcome.unanalysed = RekordboxSync.unanalysed(job.link, on: job.volume)
                outcome.needs = try? await Self.waiting(job)
                outcome.withdrawn = RekordboxSync.withdrawn(job.link, on: job.volume, id: job.volumeID, files: RekordboxSync.files(in: job.folder, on: job.volume) ?? [])
                return outcome
            }.value
            isSettling = isSettling || outcome.isSettling
            unanalysed[job.id] = outcome.unanalysed
            needs[job.id] = outcome.needs
            withdrawn[job.id] = outcome.withdrawn
            if let result = outcome.result {
                allowsRemovals.remove(job.id)
                signatures[job.id] = outcome.signature
                if result.added + result.removed > 0 {
                    log.info("rekordbox « \(job.link.name) » : \(result.added) ajouté\(result.added > 1 ? "s" : ""), \(result.removed) retiré\(result.removed > 1 ? "s" : "")")
                }
                if result.completed > 0 { log.info("rekordbox « \(job.link.name) » : jaquette ou analyse ajoutée à \(result.completed) morceau\(result.completed > 1 ? "x" : "")") }
                phases[job.id] = result.withheld > 0 ? .asksRemoval(result.withheld) : .finished(added: result.added, removed: result.removed, unreadable: outcome.unreadable)
                onSync(job.id, job.link.playlist, job.volumeID, result)
            } else if let error = outcome.error {
                if old != .failed(error) { log.error("rekordbox « \(job.link.name) » : \(error)") }
                phases[job.id] = .failed(error)
            } else if outcome.isWaiting {
                phases[job.id] = .waitingForRekordbox
            } else {
                // Rien n'a bougé : le dernier résultat reste affiché.
                switch old {
                case .finished?, .asksRemoval?: phases[job.id] = old
                default: phases[job.id] = job.link.lastSync == nil ? nil : .finished(added: 0, removed: 0, unreadable: 0)
                }
            }
        }
        isSyncing = false
        if wantsSync { request() } else if isSettling { 
            request(after: .seconds(12))
            wantsSync = false
        }
        scheduleAnalysis()
        followAnalysis()
    }

    /// Pendant une réanalyse faite à la main, compte ce qu'il reste : fermer rekordbox trop tôt l'interrompt.
    private func followAnalysis() {
        guard following == nil, needs.values.contains(where: { !$0.known.isEmpty }), Self.isRunning else { return }
        following = Task { [weak self] in
            var seen = MacCollection.lastChange()
            while let self, Self.isRunning, self.needs.values.contains(where: { !$0.known.isEmpty }) {
                try? await Task.sleep(for: .seconds(5))
                let change = MacCollection.lastChange()
                guard change != seen, !self.isSyncing, let jobs = self.jobs() else { continue }
                seen = change
                for job in jobs where self.needs[job.id]?.known.isEmpty == false {
                    if let left = try? await Self.waiting(job) { self.needs[job.id] = left }
                }
            }
            self?.following = nil
        }
    }

    // MARK: - Analyse par rekordbox

    /// Attend un moment calme, puis fait analyser ce qui est nouveau.
    private func scheduleAnalysis() {
        guard canAnalyse() != .off, automaticAnalysis == nil, analysing == nil else { return }
        automaticAnalysis = Task { [weak self] in
            // Regroupe les morceaux qui arrivent les uns après les autres.
            try? await Task.sleep(for: .seconds(30))
            while let self, self.canAnalyse() == .later || self.isSyncing || self.wantsSync { try? await Task.sleep(for: .seconds(15)) }
            guard let self else { return }
            self.automaticAnalysis = nil
            guard self.canAnalyse() == .now, RekordboxImporter.isAllowed else { return }
            await self.analyse(onlyNew: true)
        }
    }

    /// Fait importer les dossiers liés par rekordbox, attend la fin de l'analyse, puis le ferme s'il était fermé.
    /// `id` limite à une playlist. La synchronisation qui suit la fermeture copie l'analyse sur la clé.
    func analyse(_ id: String? = nil, onlyNew: Bool = false) async {
        guard analysing == nil, let jobs = jobs()?.filter({ id == nil || $0.id == id }) else { return }
        analysisError = nil
        var isOurs = false
        do {
            for job in jobs {
                let found = try await Self.waiting(job)
                needs[job.id] = found
                var left = found.new
                if onlyNew { left.subtract(attempted) }
                guard !left.isEmpty else { continue }
                guard RekordboxImporter.isAllowed else {
                    RekordboxImporter.askPermission()
                    throw RekordboxImporter.Failure.notAllowed
                }
                analysing = (job.id, left.count)
                log.info("rekordbox « \(job.link.name) » : \(left.count) morceau\(left.count > 1 ? "x" : "") à analyser")
                if try await RekordboxImporter.open() { isOurs = true }
                try await RekordboxImporter.importFolder(job.folder)
                attempted.formUnion(left)
                try? JSONEncoder().encode(attempted).write(to: attemptsFile, options: .atomic)
                let missing = await waitForAnalysis(of: left, job)
                if missing > 0 { log.warning("rekordbox « \(job.link.name) » : \(missing) morceau\(missing > 1 ? "x" : "") sans analyse") }
            }
        } catch {
            analysisError = error.localizedDescription
            log.error("Analyse rekordbox : \(error.localizedDescription)")
        }
        // Ouvert par l'utilisateur, il reste ouvert ; la clé est mise à jour quand il le ferme.
        if isOurs { await RekordboxImporter.quit() }
        analysing = nil
        request()
    }

    /// Renonce si rien n'avance pendant cinq minutes. Renvoie le nombre de morceaux restés sans analyse.
    private func waitForAnalysis(of files: Set<String>, _ job: Job) async -> Int {
        var left = files.count, progress = Date(), seen: [Date?] = []
        while left > 0, Date().timeIntervalSince(progress) < 300, RekordboxImporter.running != nil {
            try? await Task.sleep(for: .seconds(5))
            // Rien n'a été écrit : inutile de relire la collection.
            let change = MacCollection.lastChange()
            guard change != seen, let waiting = try? await Self.waiting(job) else { continue }
            seen = change
            let count = waiting.all.intersection(files).count
            if count < left { progress = Date() }
            left = count
            analysing = (job.id, left)
        }
        // Laisse rekordbox finir d'écrire le dernier morceau.
        if left == 0 { try? await Task.sleep(for: .seconds(10)) }
        return left
    }

    private nonisolated static func waiting(_ job: Job) async throws -> AnalysisNeeds {
        try await Task.detached(priority: .utility) {
            let files = RekordboxSync.files(in: job.folder, on: job.volume, order: job.order) ?? []
            // Un morceau écarté dans rekordbox n'a pas à être analysé.
            let withdrawn = RekordboxSync.withdrawn(job.link, on: job.volume, id: job.volumeID, files: files)
            return try RekordboxSync.waitingForAnalysis(files.filter { !withdrawn.contains($0.path) }, on: job.volume)
        }.value
    }

    private nonisolated static func run(_ job: Job, force: Bool, signature: Int?, backups: URL) async -> Outcome {
        var outcome = Outcome()
        guard let files = RekordboxSync.files(in: job.folder, on: job.volume, order: job.order) else { return outcome }
        func current() -> Int {
            var hasher = Hasher()
            hasher.combine(files.map(\.path))
            hasher.combine(files.map(\.size))
            hasher.combine(job.link.playlist)
            hasher.combine(RekordboxSync.lastChange(on: job.volume))
            hasher.combine(MacCollection.lastChange())
            return hasher.finalize()
        }
        if current() == signature { return outcome }
        if isRunning {
            outcome.isWaiting = !RekordboxSync.isUpToDate(job.link, folder: job.folder, on: job.volume, id: job.volumeID, files: files)
            return outcome
        }
        let prepared = await RekordboxSync.prepare(files, for: job.link)
        outcome.isSettling = prepared.isSettling
        outcome.unreadable = prepared.unreadable.count
        let details = await RekordboxSync.details(for: prepared.ready, link: job.link, on: job.volume)
        do {
            outcome.result = try RekordboxSync.apply(job.link, folder: job.folder, on: job.volume, id: job.volumeID, files: prepared.ready, details: details, backups: backups,
                                                     allowsManyRemovals: force, isRunning: { isRunning })
            if !prepared.isSettling { outcome.signature = current() }
        } catch RekordboxError.isRunning { outcome.isWaiting = true } catch { outcome.error = error.localizedDescription }
        return outcome
    }

    private func watch(_ jobs: [Job]) {
        let wanted = jobs.filter(\.canWatch)
        for id in watchers.keys where !wanted.contains(where: { $0.id == id }) { watchers[id] = nil }
        for job in wanted where watchers[job.id]?.folder != job.folder {
            guard let watcher = FolderWatcher(folder: job.folder, onChange: { [weak self] in MainActor.assumeIsolated { self?.request() } }) else { continue }
            watchers[job.id] = (job.folder, watcher)
        }
    }
}
