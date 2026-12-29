import AVFoundation
import CratePrepCore
import Foundation
import Observation

struct DownloadItem: Identifiable {
    enum Phase: Equatable {
        /// Waiting its turn for the search.
        case queued
        case searching
        /// Found, waiting its turn for the download.
        case found
        /// Requested from the user, or in their queue.
        case waiting
        case downloading
        case done
        case failed(String)
    }

    /// Identifier of the track in the playlist.
    var id: String
    var track: Track
    var phase = Phase.queued
    /// Changes with each retry, to ignore the answers of an abandoned attempt.
    var run = UUID()
    var query = 0
    /// Files found, best first; `source` is the current one.
    var sources: [SlskdPicker.Scored] = []
    var source = 0
    var transfer: SlskdTransfer?
    var requestedAt = Date()
    /// The request has been sent, slskd has not answered yet.
    var isRequesting = false
    var lastFailure: String?
    var completedAt: Date?
    /// File chosen in the manual search: no other one is tried in its place.
    var isChosen = false
    /// The file is downloaded from Deezer, not Soulseek.
    var isDeezer = false
    /// Progress tracking for direct HTTP downloads (Deezer).
    var directBytes: Int64 = 0
    var directSize: Int64 = 0
    /// Parameters for a queued Deezer download, waiting its turn.
    var deezerPending: DeezerPending?
    /// Fake lossless file kept in case nobody has better.
    var fallback: Fallback?

    /// The playlist prefers extended versions.
    var wantsExtended = false
    /// Who sent the file obtained.
    var sender: String?
    /// The file obtained is an extended version.
    var gotExtended = false
    /// The file obtained is a fake lossless file.
    var gotFake = false
    /// Sizes of the files already rejected for this track.
    var refused: Set<Int64> = []
    /// Uncertain files, offered to the user if no search gives better.
    var doubtful: [SlskdPicker.Scored] = []

    /// Searches to try in order.
    var queries: [(text: String, extended: Bool, broad: Bool)] {
        let long = wantsExtended ? SoulseekQuery.extended(for: track).map { [($0, true, false)] } ?? [] : []
        return long + SoulseekQuery.variants(for: track).map { ($0, false, false) }
            + SoulseekQuery.fallbacks(for: track).map { ($0, false, true) }
    }

    /// The current file is an extended version.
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

    struct DeezerPending {
        var result: DeezerSearchResult
        var quality: DeezerQuality
        var cacheFolder: URL
    }

    var current: SlskdPicker.Scored? { sources.indices.contains(source) ? sources[source] : nil }
    var name: String { "\(track.artist) – \(track.title)" }
    var size: Int64 { directSize > 0 ? directSize : transfer?.size ?? current?.file.size ?? 0 }
    var bytes: Int64 { phase == .done ? size : (directBytes > 0 ? directBytes : transfer?.bytesTransferred ?? 0) }
    var speed: Double { phase == .downloading ? transfer?.averageSpeed ?? 0 : 0 }
    var fraction: Double { size > 0 ? min(1, Double(bytes) / Double(size)) : 0 }

    /// The same track, to start again from the beginning.
    var restarted: DownloadItem {
        var item = DownloadItem(id: id, track: track, wantsExtended: wantsExtended)
        item.refused = refused
        item.isDeezer = isDeezer
        item.deezerPending = deezerPending
        if isDeezer && deezerPending != nil {
            item.isChosen = true
            item.phase = .queued
        } else if isChosen {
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

/// Queue of Soulseek searches and downloads, within the limits chosen in the settings.
@MainActor @Observable
final class DownloadCenter {
    private(set) var items: [DownloadItem] = []
    /// `false` when slskd has lost the Soulseek server: nothing is started in the meantime.
    private(set) var isOnline = true

    @ObservationIgnored var settings = SoulseekSettings()
    @ObservationIgnored var deezerMaxDownloads = 1 {
        didSet { if deezerMaxDownloads > oldValue { startDeezerDownloads() } }
    }
    /// Deezer downloads in progress, by `run`.
    @ObservationIgnored private var deezerTasks: [UUID: Task<Void, Never>] = [:]
    /// Called with the finished download, its file and what casts doubt on its quality.
    @ObservationIgnored var onFinish: (DownloadItem, URL, String?) -> Void = { _, _, _ in }
    /// Called when a track is given up.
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

    // MARK: - Queue kept between two launches

    private struct QueuedDownload: Codable, Equatable {
        var id: String
        var track: Track
        /// File chosen by hand.
        var chosen: SlskdPicker.Scored?
        var failure: String?
        var wantsExtended: Bool?
        var refused: Set<Int64>?
    }

    /// Resumes the queue from last time, without the tracks that are no longer missing.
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
        if activeCount > 0 { log.info(L("Queue resumed: \(activeCount) downloads")) }
        saveQueue()
    }

    private func saveQueue() {
        let queue = items.filter { $0.phase != .done && !$0.isDeezer }.map {
            QueuedDownload(id: $0.id, track: $0.track, chosen: $0.isChosen ? $0.current : nil, failure: $0.failure,
                           wantsExtended: $0.wantsExtended ? true : nil, refused: $0.refused.isEmpty ? nil : $0.refused)
        }
        guard queue != savedQueue else { return }
        savedQueue = queue
        do { try JSONEncoder().encode(queue).write(to: queueFile, options: .atomic) } catch {
            log.warning(L("Queue not saved: \(error.localizedDescription)"))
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

    /// Downloads a specific file, instead of what was planned for this track.
    func add(_ entry: TrackEntry, choosing hit: SoulseekHit) {
        if let existing = self[entry.id] {
            items.removeAll { $0.id == entry.id }
            if !existing.isFinished { discard(existing) }
        }
        var item = DownloadItem(id: entry.id, track: entry.track)
        item.isChosen = true
        item.sources = [hit.source]
        item.phase = .found
        // Requested by hand: it goes ahead of the automatic queue.
        items.insert(item, at: 0)
        saveQueue()
        startLoop()
    }

    /// Downloads a track from Deezer in the background and delivers it through the normal pipeline.
    func addDeezer(_ entry: TrackEntry, result: DeezerSearchResult, quality: DeezerQuality, cacheFolder: URL) {
        if let existing = self[entry.id] {
            items.removeAll { $0.id == entry.id }
            if !existing.isFinished { discard(existing) }
        }
        var item = DownloadItem(id: entry.id, track: entry.track)
        item.isChosen = true
        item.isDeezer = true
        item.deezerPending = .init(result: result, quality: quality, cacheFolder: cacheFolder)
        item.phase = .queued
        items.insert(item, at: 0)
        saveQueue()
        startDeezerDownloads()
    }

    private func startDeezerDownloads() {
        var active = items.filter { $0.isDeezer && $0.phase == .downloading }.count
        for item in items where item.isDeezer && item.phase == .queued && active < deezerMaxDownloads {
            guard let pending = item.deezerPending else { continue }
            active += 1
            launchDeezerDownload(item, pending: pending)
        }
    }

    private func launchDeezerDownload(_ item: DownloadItem, pending: DownloadItem.DeezerPending) {
        update(item.id) { $0.phase = .downloading }
        let run = item.run, id = item.id
        let result = pending.result, quality = pending.quality, cacheFolder = pending.cacheFolder
        // A folder of its own: two tracks can have the same name, and the automatic filing must not see an unfinished file.
        let folder = cacheFolder.appendingPathComponent(UUID().uuidString)
        deezerTasks[run] = Task {
            var isDelivered = false
            defer {
                deezerTasks[run] = nil
                if !isDelivered { try? FileManager.default.removeItem(at: folder) }
            }
            let maxAttempts = 3
            var lastError: Error = DeezerDownloadError.networkError
            for attempt in 1...maxAttempts {
                if attempt > 1 {
                    let delay = attempt == 2 ? 5.0 : 15.0
                    self.log.info(L("Deezer: retrying \(result.artist) \u{2013} \(result.title) in \(Int(delay)) s"))
                    self.update(id) { $0.directBytes = 0; $0.directSize = 0 }
                    try? await Task.sleep(for: .seconds(delay))
                    guard self[id]?.run == run else { return }
                }
                do {
                    let client = DeezerDownloadClient()
                    let downloadURL = try await client.requestDownload(trackLink: result.deezerLink, quality: quality)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let safe = "\(result.artist) - \(result.title)".replacingOccurrences(of: "/", with: "-")
                    let destination = folder.appendingPathComponent("\(safe).\(quality.fileExtension)")
                    FileManager.default.createFile(atPath: destination.path, contents: nil)
                    try await client.download(downloadURL, to: destination) { received, total in
                        Task { @MainActor in
                            guard self[id]?.run == run else { return }
                            self.update(id) { $0.directBytes = received; $0.directSize = total }
                        }
                    }
                    guard self[id]?.run == run else { return }
                    self.log.info(L("Deezer: \(result.artist) \u{2013} \(result.title) downloaded"))
                    self.update(id) { $0.phase = .done }
                    isDelivered = true
                    self.onFinish(self[id] ?? item, destination, nil)
                    self.startDeezerDownloads()
                    return
                } catch is CancellationError {
                    return
                } catch let error as DeezerDownloadError where attempt < maxAttempts && error.isRetryable {
                    lastError = error
                    self.log.warning(L("Deezer: \(result.artist) \u{2013} \(result.title), attempt \(attempt) failed. \(error.localizedDescription)"))
                    continue
                } catch {
                    lastError = error
                    break
                }
            }
            guard self[id]?.run == run else { return }
            self.log.error(L("Deezer: \(result.artist) \u{2013} \(result.title) failed. \(lastError.localizedDescription)"))
            self.update(id) { $0.phase = .failed(lastError.localizedDescription) }
            self.onFailure(self[id] ?? item)
            self.startDeezerDownloads()
        }
    }

    func retry(_ id: String) {
        guard let item = self[id], item.isFinished else { return }
        update(id) { $0 = item.restarted }
        saveQueue()
        if item.isDeezer { startDeezerDownloads() } else { startLoop() }
    }

    func cancel(_ id: String) {
        guard let item = self[id] else { return }
        items.removeAll { $0.id == id }
        saveQueue()
        guard !item.isFinished else { return }
        log.info(L("Cancelled: \(item.name)"))
        discard(item)
        if item.isDeezer { startDeezerDownloads() }
    }

    /// Gives up what comes from this user and moves on to the others.
    func drop(_ username: String) {
        for item in items where !item.isFinished {
            let wasCurrent = item.current?.username == username
            update(item.id) {
                let kept = $0.sources.enumerated().filter { $0.offset <= item.source || $0.element.username != username }
                $0.sources = kept.map(\.element)
            }
            // A finished transfer, being checked, runs its course.
            guard wasCurrent, item.phase == .found || (item.isTransferring && item.transfer?.isSucceeded != true) else { continue }
            discard(item)
            update(item.id) { $0.run = UUID() }
            if let current = self[item.id] { nextSource(current, reason: L("user blocked")) }
        }
    }

    func cancelAll() { for item in items where !item.isFinished { cancel(item.id) } }
    func clearFinished() {
        items.removeAll(where: \.isFinished)
        saveQueue()
    }

    // MARK: - Engine

    func engineStarted() async {
        // Leftovers of a previous session: the app no longer follows them.
        let leftovers = (try? await client.downloads(connection: connection)) ?? []
        for transfer in leftovers { await client.removeDownload(transfer, connection: connection) }
        sweepIncomplete()
        isEngineReady = true
        isOnline = true
        startLoop()
    }

    /// What was in progress will resume at the next start.
    func engineStopped() {
        isEngineReady = false
        loop?.cancel()
        loop = nil
        for item in items where !item.isFinished && !item.isDeezer {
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

    /// slskd keeps the pieces of abandoned files: they are deleted when nothing is in progress any more.
    private func sweepIncomplete() {
        let swept = AudioScanner.sweep(settings.incompleteFolder, olderThan: 0)
        if swept.count > 0 { log.info(L("Cache: \(swept.count) incomplete files deleted (\(swept.bytes.formatted(.byteCount(style: .file))))")) }
    }

    private func tick() async {
        await refreshTransfers()
        guard !Task.isCancelled else { return }
        let online = await client.isLoggedIn(connection: connection)
        guard !Task.isCancelled else { return }
        if online != isOnline {
            isOnline = online
            if online { log.info(L("Reconnected to the Soulseek server")) } else { log.warning(L("Soulseek server disconnected, the queue is waiting for it to return")) }
        }
        guard online else { return }

        if let next = items.first(where: { $0.phase == .found }),
           downloadGate.start(active: items.filter { $0.isTransferring && !$0.isDeezer }.count, limit: settings.maxDownloads, cooldown: settings.cooldown) {
            update(next.id) {
                $0.phase = .waiting
                $0.isRequesting = true
                $0.requestedAt = Date()
            }
            Task { await request(next) }
        }
        // No need to search long before being able to download: the results would be stale.
        let ahead = items.filter { $0.phase == .found }.count
        if ahead < settings.maxDownloads, let next = items.first(where: { $0.phase == .queued && !$0.isDeezer }),
           searchGate.start(active: items.filter { $0.phase == .searching }.count, limit: settings.maxSearches, cooldown: settings.cooldown) {
            update(next.id) { $0.phase = .searching }
            Task { await search(next) }
        }
    }

    // MARK: - Search

    /// Search started by hand, outside the queue. `progress` receives the number of files already found.
    func manualSearch(_ query: String, progress: (Int) -> Void) async throws -> [SlskdPeerResponse] {
        log.info(L("Manual search “\(query)”"))
        let client = client, connection = connection
        let id = try await client.search(query, connection: connection)
        // Outside this task: the search is also deleted when the window closes.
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
        log.info(L("Search “\(query)”"))
        do {
            let id = try await client.search(query, connection: connection)
            var results = 0
            // The search ends by itself; beyond a minute, take what has arrived.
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
                log.info(L("\(item.name): \(results) files from \(responses.count) users, \(sources.count) kept"))
                update(item.id) { $0.sources = sources; $0.phase = .found }
            } else if item.query + 1 < queries.count {
                log.info(extended ? L("\(item.name): nothing usable among \(results) files, no extended version")
                    : L("\(item.name): nothing usable among \(results) files, trying again with “\(queries[item.query + 1].text)”"))
                update(item.id) { $0.query += 1; $0.phase = .queued; $0.doubtful = doubtful }
            } else if !doubtful.isEmpty {
                let proposals = Array(SlskdPicker.best(doubtful).prefix(settings.maxSources))
                log.info(L("\(item.name): nothing certain, the closest file will need a review (\(proposals[0].doubt ?? ""))"))
                update(item.id) { $0.sources = proposals; $0.phase = .found }
            } else {
                fail(item, results == 0 ? L("No results") : L("\(results) files found, none suitable (version, format, bitrate, duration or artist)"))
            }
        } catch {
            guard isCurrent(item) else { return }
            if await !client.isLoggedIn(connection: connection), isCurrent(item) {
                log.warning(L("\(item.name): search interrupted by a disconnection, it will be restarted"))
                update(item.id) { $0.phase = .queued }
            } else if isCurrent(item) {
                fail(item, L("Search failed: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: - Download

    private func request(_ item: DownloadItem) async {
        guard let pick = item.current else { return fail(item, L("No source")) }
        log.info(L("Requesting from \(pick.username): \(pick.file.displayName)"))
        let file = SlskdDownloadRequest(filename: pick.file.filename, size: pick.file.size)
        do {
            try await client.download(username: pick.username, files: [file], connection: connection)
            guard isCurrent(item) else { return discard(item) }
            update(item.id) { $0.isRequesting = false; $0.requestedAt = Date() }
        } catch {
            guard isCurrent(item) else { return discard(item) }
            if await !client.isLoggedIn(connection: connection) {
                guard isCurrent(item) else { return }
                log.warning(L("\(item.name): request interrupted by a disconnection, it will be restarted"))
                update(item.id) { $0.phase = .found; $0.isRequesting = false }
            } else if isCurrent(item) {
                nextSource(item, reason: SlskdTransfer.known(error.localizedDescription) ?? error.localizedDescription)
            }
        }
    }

    private func refreshTransfers() async {
        guard items.contains(where: { $0.isTransferring && !$0.isDeezer }) else { return }
        let transfers: [SlskdTransfer]
        do { transfers = try await client.downloads(connection: connection) } catch {
            if !Task.isCancelled { log.warning(L("Download status unreadable: \(error.localizedDescription)")) }
            return
        }
        guard !Task.isCancelled else { return }
        for item in items where item.isTransferring && !item.isRequesting && !item.isDeezer {
            let matches = transfers.filter { Self.isTransfer($0, of: item) }
            guard let transfer = matches.first(where: { !$0.isCompleted }) ?? matches.last else {
                // The list may have been read just before the request arrived.
                if Date().timeIntervalSince(item.requestedAt) > 15 { nextSource(item, reason: L("transfer gone")) }
                continue
            }
            if transfer.isSucceeded {
                finish(item, transfer)
            } else if transfer.isCompleted {
                Task { await client.removeDownload(transfer, connection: connection) }
                nextSource(item, reason: transfer.failureReason)
            } else if transfer.isInProgress {
                if item.phase != .downloading { log.info(L("\(item.name): downloading from \(transfer.username)")) }
                update(item.id) { $0.phase = .downloading; $0.transfer = transfer }
            } else if Date().timeIntervalSince(item.requestedAt) > Double(settings.queueTimeout) * 60 {
                Task { await client.removeDownload(transfer, connection: connection) }
                nextSource(item, reason: L("still queued after \(settings.queueTimeout) min"))
            } else {
                update(item.id) { $0.phase = .waiting; $0.transfer = transfer }
            }
        }
    }

    private func finish(_ item: DownloadItem, _ transfer: SlskdTransfer) {
        guard let file = Self.localFile(for: transfer, in: settings.finishedFolder) else {
            // slskd moves the file right after the end of the transfer.
            guard let date = item.completedAt else { return update(item.id) { $0.completedAt = Date(); $0.transfer = transfer } }
            if Date().timeIntervalSince(date) > 20 { fail(item, L("File finished but not found in the cache")) }
            return
        }
        Task { await client.removeDownload(transfer, connection: connection) }
        // The transfer is no longer followed during the check.
        update(item.id) { $0.isRequesting = true; $0.transfer = transfer }
        log.info(L("Finished: \(file.lastPathComponent) (\(item.size.formatted(.byteCount(style: .file))))"))
        let checksFakes = settings.rejectsFakes
        guard checksFakes || item.current?.doubt != nil else { return deliver(item, file, doubt: nil, extended: item.isExtendedSource) }
        Task {
            // The folder of finished downloads is filed automatically: the file leaves it while it is being checked.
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
            if question == L("Unknown duration"), length != nil, current.track.duration != nil {
                // The file is here: its real duration settles the doubt, or makes it more precise.
                question = SlskdPicker.lengthDoubt(length, for: current.track)
                if let length, let wanted = current.track.duration, abs(length - wanted) > 30 {
                    try? manager.removeItem(at: folder)
                    return nextSource(current, reason: question ?? L("different duration"))
                }
            }
            if doubt == nil, let question {
                if let fallback = current.fallback { try? manager.removeItem(at: fallback.file.deletingLastPathComponent()) }
                return deliver(current, aside, doubt: question, extended: current.isExtendedSource)
            }
            guard let doubt else {
                if let fallback = current.fallback { try? manager.removeItem(at: fallback.file.deletingLastPathComponent()) }
                // Nothing to report: it goes back to the folder that is filed automatically.
                try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard (try? manager.moveItem(at: aside, to: file)) != nil else { return fail(current, L("The file could not be moved within the cache")) }
                try? manager.removeItem(at: folder)
                return deliver(current, file, doubt: nil, extended: current.isExtendedSource)
            }
            let reason = L("probably fake lossless, \(doubt)") + (question.map { ". \($0)" } ?? "")
            if current.isChosen { return deliver(current, aside, doubt: reason, extended: current.isExtendedSource, isFake: true) }
            // The first one found is enough as a fallback.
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
        if let doubt { log.warning(L("\(item.name): \(doubt)")) }
        onFinish(self[item.id] ?? item, file, doubt)
    }

    /// Files set aside, not to be deleted.
    var heldFiles: [String] { items.compactMap { $0.fallback?.file.path } }
    /// A check or a Deezer download is in progress: its files do not belong to anyone yet.
    var isBusy: Bool { items.contains { $0.isRequesting || ($0.isDeezer && $0.phase == .downloading) } }

    private func nextSource(_ item: DownloadItem, reason: String) {
        log.warning(L("\(item.name): failed with \(item.current?.username ?? "?"), \(reason)"))
        // No usable extended version: the short version will do.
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
            log.info(L("\(item.name): nobody has better, the fake lossless file is offered"))
            return deliver(item, fallback.file, doubt: fallback.doubt, extended: fallback.isExtended, sender: fallback.username, isFake: true)
        }
        log.error(L("\(item.name): given up. \(message)"))
        update(item.id) { $0.phase = .failed(message); $0.isRequesting = false }
        onFailure(item)
    }

    /// Stops an abandoned download, or removes its transfer from slskd.
    private func discard(_ item: DownloadItem) {
        if item.isDeezer {
            deezerTasks[item.run]?.cancel()
            return
        }
        guard item.current != nil else { return }
        Task {
            let transfers = (try? await client.downloads(connection: connection)) ?? []
            for transfer in transfers where Self.isTransfer(transfer, of: item) {
                await client.removeDownload(transfer, connection: connection)
            }
        }
    }

    // MARK: - Tools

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

    /// slskd cleans up the file name and numbers it if it already exists: the size settles it.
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
    var finishedFolder: URL { LegacyFolder.url("Soulseek finished", formerly: "Soulseek terminés", in: cacheFolder) }
    /// Downloads being checked, or suspected of being fake lossless files.
    var doubtfulFolder: URL { LegacyFolder.url("Soulseek to check", formerly: "Soulseek à contrôler", in: cacheFolder) }
    var incompleteFolder: URL { LegacyFolder.url("Soulseek incomplete", formerly: "Soulseek en cours", in: cacheFolder) }
}
