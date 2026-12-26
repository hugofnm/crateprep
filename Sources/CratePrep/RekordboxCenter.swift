import AppKit
import CratePrepCore
import Observation

/// Keeps the rekordbox playlists of the drive up to date with the linked folders, when rekordbox is closed.
@MainActor @Observable
final class RekordboxCenter {
    enum Phase: Equatable {
        case waitingForRekordbox
        case syncing
        case finished(added: Int, removed: Int, unreadable: Int)
        /// Too many files disappeared at once: the user confirms.
        case asksRemoval(Int)
        case failed(String)
    }

    struct Job: Sendable {
        var id: String
        var link: RekordboxLink
        var folder: URL
        var volume: URL
        var volumeID: String
        /// Filed tracks, in the order of the playlist.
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
    /// Tracks of the drive that rekordbox has not analysed yet.
    private(set) var unanalysed: [String: Int] = [:]
    /// What rekordbox still has to analyse on the Mac.
    private(set) var needs: [String: AnalysisNeeds] = [:]
    /// Files of the folder that rekordbox took out of the playlist.
    private(set) var withdrawn: [String: Set<String>] = [:]
    private(set) var isSyncing = false
    /// Playlist that rekordbox is analysing, and what is left.
    private(set) var analysing: (id: String, left: Int)?
    private(set) var analysisError: String?

    enum Permission { case off, later, now }
    @ObservationIgnored var canAnalyse: () -> Permission = { .off }
    /// Files already offered to rekordbox: a sound it cannot analyse does not reopen it endlessly.
    @ObservationIgnored private var attempted: Set<String> = []
    @ObservationIgnored private let attemptsFile: URL
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var automaticAnalysis: Task<Void, Never>?

    /// The linked playlists whose drive is plugged in and free; `nil` if it is necessary to wait.
    @ObservationIgnored var jobs: () -> [Job]? = { [] }
    @ObservationIgnored var onSync: (_ id: String, _ playlist: [String], _ volume: String, RekordboxResult) -> Void = { _, _, _, _ in }
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored private let backups: URL
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var wantsSync = false
    @ObservationIgnored private var watchers: [String: (folder: URL, watcher: FolderWatcher)] = [:]
    @ObservationIgnored private var allowsRemovals: Set<String> = []
    /// State of the files at the last successful sync: if it has not changed, the drive is not touched.
    @ObservationIgnored private var signatures: [String: Int] = [:]

    init(log: ActivityLog, folder: URL) {
        self.log = log
        backups = LegacyFolder.moved("rekordbox copies", formerly: "Copies rekordbox", in: folder)
        attemptsFile = folder.appendingPathComponent("analyses.json")
        if let data = try? Data(contentsOf: attemptsFile) { attempted = (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? [] }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, Self.isRekordbox(app) else { return }
            MainActor.assumeIsolated { self?.request() }
        }
    }

    private nonisolated static func isRekordbox(_ app: NSRunningApplication) -> Bool { app.bundleIdentifier?.hasPrefix("com.pioneerdj.rekordbox") == true }
    private nonisolated static var isRunning: Bool { NSWorkspace.shared.runningApplications.contains { isRekordbox($0) && !$0.isTerminated } }

    /// Groups requests that are close together.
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

    /// The link has just changed: the drive is read again even if no file has moved.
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

    /// Watching a folder must not hold the drive back.
    func releaseKeys() { watchers = [:] }

    /// Waits for the end of the requested sync.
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
                    log.info(L("rekordbox “\(job.link.name)”: \(result.added) added, \(result.removed) removed"))
                }
                if result.completed > 0 { log.info(L("rekordbox “\(job.link.name)”: cover or analysis added to \(result.completed) tracks")) }
                phases[job.id] = result.withheld > 0 ? .asksRemoval(result.withheld) : .finished(added: result.added, removed: result.removed, unreadable: outcome.unreadable)
                onSync(job.id, job.link.playlist, job.volumeID, result)
            } else if let error = outcome.error {
                if old != .failed(error) { log.error(L("rekordbox “\(job.link.name)”: \(error)")) }
                phases[job.id] = .failed(error)
            } else if outcome.isWaiting {
                phases[job.id] = .waitingForRekordbox
            } else {
                // Nothing has changed: the last result stays displayed.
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

    /// During a reanalysis done by hand, counts what is left: closing rekordbox too early interrupts it.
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

    // MARK: - Analysis by rekordbox

    /// Waits for a quiet moment, then has what is new analysed.
    private func scheduleAnalysis() {
        guard canAnalyse() != .off, automaticAnalysis == nil, analysing == nil else { return }
        automaticAnalysis = Task { [weak self] in
            // Groups the tracks that arrive one after the other.
            try? await Task.sleep(for: .seconds(30))
            while let self, self.canAnalyse() == .later || self.isSyncing || self.wantsSync { try? await Task.sleep(for: .seconds(15)) }
            guard let self else { return }
            self.automaticAnalysis = nil
            guard self.canAnalyse() == .now, RekordboxImporter.isAllowed else { return }
            await self.analyse(onlyNew: true)
        }
    }

    /// Has rekordbox import the linked folders, waits for the end of the analysis, then closes it if it was closed.
    /// `id` limits to one playlist. The sync that follows the closing copies the analysis to the drive.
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
                log.info(L("rekordbox “\(job.link.name)”: \(left.count) tracks to analyse"))
                if try await RekordboxImporter.open() { isOurs = true }
                try await RekordboxImporter.importFolder(job.folder)
                attempted.formUnion(left)
                try? JSONEncoder().encode(attempted).write(to: attemptsFile, options: .atomic)
                let missing = await waitForAnalysis(of: left, job)
                if missing > 0 { log.warning(L("rekordbox “\(job.link.name)”: \(missing) tracks without analysis")) }
            }
        } catch {
            analysisError = error.localizedDescription
            log.error(L("rekordbox analysis: \(error.localizedDescription)"))
        }
        // Opened by the user, it stays open; the drive is updated when they close it.
        if isOurs { await RekordboxImporter.quit() }
        analysing = nil
        request()
    }

    /// Gives up if nothing moves for five minutes. Returns the number of tracks left without analysis.
    private func waitForAnalysis(of files: Set<String>, _ job: Job) async -> Int {
        var left = files.count, progress = Date(), seen: [Date?] = []
        while left > 0, Date().timeIntervalSince(progress) < 300, RekordboxImporter.running != nil {
            try? await Task.sleep(for: .seconds(5))
            // Nothing was written: no need to read the collection again.
            let change = MacCollection.lastChange()
            guard change != seen, let waiting = try? await Self.waiting(job) else { continue }
            seen = change
            let count = waiting.all.intersection(files).count
            if count < left { progress = Date() }
            left = count
            analysing = (job.id, left)
        }
        // Lets rekordbox finish writing the last track.
        if left == 0 { try? await Task.sleep(for: .seconds(10)) }
        return left
    }

    private nonisolated static func waiting(_ job: Job) async throws -> AnalysisNeeds {
        try await Task.detached(priority: .utility) {
            let files = RekordboxSync.files(in: job.folder, on: job.volume, order: job.order) ?? []
            // A track left out in rekordbox does not need to be analysed.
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
