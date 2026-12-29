import Foundation

public enum SoulseekError: LocalizedError {
    case notConfigured, connectionFailed, searchFailed, downloadFailed, invalidResponse
    /// Refusal from slskd, with its message.
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: L("Soulseek is not configured. Enter the slskd address and API key in the settings.")
        case .connectionFailed: L("slskd cannot be reached. Check that it is running and that the address is correct.")
        case .searchFailed: L("The Soulseek search failed.")
        case .downloadFailed: L("The Soulseek download failed.")
        case .invalidResponse: L("Unexpected response from slskd.")
        case .server(let message): message
        }
    }
}

public enum AudioPreference: String, Codable, CaseIterable, Sendable, Identifiable {
    case flac, mp3, aac, aiff, wav

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .flac: "FLAC"
        case .mp3: "MP3"
        case .aac: "AAC (M4A)"
        case .aiff: "AIFF"
        case .wav: "WAV"
        }
    }

    var extensions: Set<String> {
        switch self {
        case .flac: ["flac"]
        case .mp3: ["mp3"]
        case .aac: ["m4a", "aac", "mp4"]
        case .aiff: ["aiff", "aif"]
        case .wav: ["wav"]
        }
    }
}

public struct SoulseekSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var username = ""
    public var password = ""
    public var preferredFormats: [AudioPreference] = [.flac, .mp3]
    public var minBitrate = 256
    /// Converts an equivalent format to the wanted one: on Soulseek when nobody has better, and in the watched folder.
    public var convertsFormats = true
    /// Slims down lossless files downloaded or taken from the watched folder.
    public var losslessQuality = LosslessQuality.compatible
    /// Bitrate of the MP3 and AAC files created by conversion.
    public var conversionBitrate = 320
    /// An MP3 inflated to FLAC or AIFF is discarded if another user has better.
    public var rejectsFakes = true
    public var autoDownload = false
    /// Searches again, once a day, for tracks that were not found.
    public var retriesDaily = true
    /// Blocks whoever sent a fake lossless file that the user rejects.
    public var blocksFakeSenders = true
    /// Users from whom nothing is wanted any more.
    public var blockedUsers: [String] = []
    /// Searches run at the same time.
    public var maxSearches = 3
    /// Downloads requested at the same time, including waiting in other users' queues.
    public var maxDownloads = 3
    /// Seconds between two starts, for searches as well as downloads.
    public var cooldown = 5
    /// Minutes spent in a user's queue before trying another one.
    public var queueTimeout = 3
    /// Users tried before giving up on a track.
    public var maxSources = 5
    public var cacheFolder = URL.cachesDirectory.appendingPathComponent("CratePrep").path
    /// Shares a buffer folder, topped up to `bufferCount` files.
    public var sharesBuffer = true
    public var bufferFolder = LegacyFolder.url("Buffer folder", formerly: "Dossier tampon", in: URL.applicationSupportDirectory.appendingPathComponent("CratePrep").path).path
    public var bufferCount = 15
    /// Personal folder shared as well, if one is chosen.
    public var sharedFolder: String?
    /// Also shares the folders of the playlists filed on a drive, as long as it is plugged in.
    public var sharesPlaylists = false

    public init() {}

    public var conversionRules: ConversionRules {
        ConversionRules(formats: convertsFormats ? preferredFormats : [], lossless: losslessQuality, bitrate: conversionBitrate)
    }

    /// A setting missing from an old save takes its default value.
    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ value: inout T) throws {
            value = try box.decodeIfPresent(T.self, forKey: key) ?? value
        }
        try read(.enabled, &enabled)
        try read(.username, &username)
        try read(.password, &password)
        try read(.preferredFormats, &preferredFormats)
        try read(.minBitrate, &minBitrate)
        try read(.convertsFormats, &convertsFormats)
        try read(.losslessQuality, &losslessQuality)
        try read(.conversionBitrate, &conversionBitrate)
        try read(.rejectsFakes, &rejectsFakes)
        try read(.autoDownload, &autoDownload)
        try read(.retriesDaily, &retriesDaily)
        try read(.blocksFakeSenders, &blocksFakeSenders)
        try read(.blockedUsers, &blockedUsers)
        try read(.maxSearches, &maxSearches)
        try read(.maxDownloads, &maxDownloads)
        try read(.cooldown, &cooldown)
        try read(.queueTimeout, &queueTimeout)
        try read(.maxSources, &maxSources)
        try read(.cacheFolder, &cacheFolder)
        try read(.sharesBuffer, &sharesBuffer)
        try read(.bufferFolder, &bufferFolder)
        try read(.bufferCount, &bufferCount)
        try read(.sharesPlaylists, &sharesPlaylists)
        sharedFolder = try box.decodeIfPresent(String.self, forKey: .sharedFolder)
    }
}

/// Limits the number of simultaneous operations and spaces out their starts.
public struct LaunchGate: Sendable {
    private var lastStart: Date?

    public init() {}

    /// Reserves a start if it is allowed now.
    public mutating func start(active: Int, limit: Int, cooldown: Int, now: Date = Date()) -> Bool {
        guard active < limit else { return false }
        if let lastStart, now.timeIntervalSince(lastStart) < Double(cooldown) { return false }
        lastStart = now
        return true
    }
}

public enum SoulseekQuery {
    /// Searches to try in order: the full title, then without the mentions that often block the search.
    public static func variants(for track: Track) -> [String] {
        let full = clean("\(track.artist) \(track.title)")
        let (artist, title) = simplified(track)
        let short = clean("\(artist) \(title)")
        return short.isEmpty || short == full ? [full] : [full, short]
    }

    /// Last-resort searches: the title alone, then the artist alone. Their results require stricter sorting (`broad`).
    public static func fallbacks(for track: Track) -> [String] {
        let (artist, title) = simplified(track)
        var seen = Set(variants(for: track).map { $0.lowercased() })
        return [clean(title), clean(artist)].filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    private static func simplified(_ track: Track) -> (artist: String, title: String) {
        // A remix remains indicated: without it, another track would be found.
        let title = track.title
            .replacingOccurrences(of: #"[\(\[][^\)\]]*\b(feat|ft|featuring|with|radio edit|original mix|remaster(ed)?)\b[^\)\]]*[\)\]]"#,
                                  with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s-\s.*\b(radio edit|original mix|remaster(ed)?)\b.*$"#,
                                  with: " ", options: [.regularExpression, .caseInsensitive])
        let artist = track.artist.replacingOccurrences(of: #"(\s*[,&]\s|\s(feat|ft)\b\.?).*$"#, with: " ",
                                                       options: [.regularExpression, .caseInsensitive])
        return (artist, title)
    }

    /// Search for the extended version, `nil` if the title already refers to one.
    public static func extended(for track: Track) -> String? {
        Track.isExtended(track.title) ? nil : variants(for: track).last.map { "\($0) extended" }
    }

    /// On Soulseek, a word preceded by a hyphen is excluded from the search.
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"[-–—\(\)\[\],&/\\:;"*!?]+"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// MARK: - API response models

public struct SlskdSearchResponse: Decodable, Sendable {
    public var id: String
    public var searchText: String?
    public var state: String?
    public var responses: [SlskdPeerResponse]?
    /// Files received so far, known before the end of the search.
    public var fileCount: Int?

    /// slskd combines states, for example "Completed, TimedOut".
    public var isCompleted: Bool { state?.contains("Completed") == true }

    enum CodingKeys: String, CodingKey {
        case id, searchText, state, responses, fileCount
    }
}

public struct SlskdPeerResponse: Decodable, Sendable {
    public var username: String
    public var files: [SlskdFile]?
    public var hasFreeUploadSlot: Bool?
    public var uploadSpeed: Int?
    public var queueLength: Int?
}

public struct SlskdFile: Codable, Equatable, Sendable {
    public var filename: String
    public var size: Int64?
    public var bitRate: Int?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var length: Int?

    public var fileExtension: String {
        (filename as NSString).pathExtension.lowercased()
    }

    public var displayName: String {
        // Soulseek paths follow the Windows form.
        filename.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? filename
    }
}

public struct SlskdTransfer: Decodable, Sendable {
    public var id: String
    public var username: String
    public var filename: String
    public var state: String
    public var bytesTransferred: Int64?
    public var size: Int64?
    /// Bytes per second.
    public var averageSpeed: Double?
    public var placeInQueue: Int?
    /// Reason for the failure.
    public var exception: String?

    /// slskd combines states, for example "Completed, Rejected".
    public var isCompleted: Bool { state.contains("Completed") }
    public var isSucceeded: Bool { isCompleted && state.contains("Succeeded") }
    public var isInProgress: Bool { state.contains("InProgress") }

    public var failureReason: String {
        let text = exception ?? ""
        func has(_ words: String) -> Bool { text.localizedCaseInsensitiveContains(words) }
        if has("share") && !has("shared file") { return L("refused, files must be shared (“\(text)”)") }
        if has("too many") { return L("refused, too many requests (“\(text)”)") }
        if has("connection closed") || has("connection reset") { return L("connection dropped by the user") }
        if state.contains("Rejected") { return L("refused (“\(text)”)") }
        if state.contains("TimedOut") { return L("the user is not responding") }
        guard text.isEmpty else { return Self.known(text) ?? text }
        return state.contains("Cancelled") ? L("the transfer was cancelled") : L("the transfer failed")
    }

    /// Frequent messages of slskd, which only speaks English; `nil` for the others.
    public static func known(_ text: String) -> String? {
        func has(_ words: String) -> Bool { text.localizedCaseInsensitiveContains(words) }
        if has("timed out") { return L("the user is not responding") }
        if has("failed by remote client") { return L("the user could not send the file") }
        if has("remote size") { return L("the user's file has changed since the search") }
        return nil
    }
}

/// slskd groups transfers by user, then by folder.
struct SlskdUserTransfers: Decodable {
    struct Directory: Decodable { var files: [SlskdTransfer]? }
    var directories: [Directory]?
}

public struct SlskdDownloadRequest: Encodable, Sendable {
    public var filename: String
    public var size: Int64?

    public init(filename: String, size: Int64? = nil) {
        self.filename = filename
        self.size = size
    }
}

// MARK: - Client

public struct SlskdConnection: Sendable {
    public var host: String
    public var apiKey: String
    public init(host: String, apiKey: String) { self.host = host; self.apiKey = apiKey }
}

public actor SlskdClient {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Search

    public func search(_ query: String, connection: SlskdConnection) async throws -> String {
        guard var request = makeRequest(connection, path: "/api/v0/searches", method: "POST") else {
            throw SoulseekError.connectionFailed
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = ["searchText": query]
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data, or: .searchFailed)
        guard let result = try? JSONDecoder().decode(SlskdSearchResponse.self, from: data) else {
            throw SoulseekError.invalidResponse
        }
        return result.id
    }

    public func searchResults(_ searchID: String, includeResponses: Bool = true, connection: SlskdConnection) async throws -> SlskdSearchResponse {
        guard let request = makeRequest(connection, path: "/api/v0/searches/\(searchID)?includeResponses=\(includeResponses)") else {
            throw SoulseekError.connectionFailed
        }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SoulseekError.searchFailed }
        return try JSONDecoder().decode(SlskdSearchResponse.self, from: data)
    }

    public func deleteSearch(_ searchID: String, connection: SlskdConnection) async {
        guard var request = makeRequest(connection, path: "/api/v0/searches/\(searchID)", method: "DELETE") else { return }
        request.timeoutInterval = 5
        _ = try? await session.data(for: request)
    }

    // MARK: - Downloads

    public func download(username: String, files: [SlskdDownloadRequest], connection: SlskdConnection) async throws {
        guard var request = makeRequest(connection, path: "/api/v0/transfers/downloads/\(Self.escape(username))", method: "POST") else {
            throw SoulseekError.connectionFailed
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(files)
        // slskd contacts the user first, which can take a while.
        request.timeoutInterval = 60
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data, or: .downloadFailed)
    }

    public func downloads(connection: SlskdConnection) async throws -> [SlskdTransfer] {
        guard let request = makeRequest(connection, path: "/api/v0/transfers/downloads") else { throw SoulseekError.connectionFailed }
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data, or: .invalidResponse)
        return try JSONDecoder().decode([SlskdUserTransfers].self, from: data)
            .flatMap { $0.directories ?? [] }.flatMap { $0.files ?? [] }
    }

    /// Cancels the transfer and removes it from the slskd list. A file already finished stays on disk.
    public func removeDownload(_ transfer: SlskdTransfer, connection: SlskdConnection) async {
        await remove(transfer, from: "downloads", connection: connection)
    }

    private func remove(_ transfer: SlskdTransfer, from list: String, connection: SlskdConnection) async {
        let path = "/api/v0/transfers/\(list)/\(Self.escape(transfer.username))/\(transfer.id)"
        // A transfer in progress must first be cancelled, then removed.
        for _ in 0..<(transfer.isCompleted ? 1 : 2) {
            guard let request = makeRequest(connection, path: "\(path)?remove=true", method: "DELETE") else { return }
            _ = try? await session.data(for: request)
        }
    }

    // MARK: - Shares

    /// Reads the shared folders again. slskd notices a configuration change by itself, within a few seconds.
    public func rescanShares(afterChange: Bool, connection: SlskdConnection) async throws {
        if afterChange {
            for _ in 0..<20 {
                if await shareState(connection)?.scanPending == true { break }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        guard var request = makeRequest(connection, path: "/api/v0/shares", method: "PUT") else { throw SoulseekError.connectionFailed }
        request.timeoutInterval = 60
        for attempt in 1... {
            let (data, response) = try await session.data(for: request)
            // 409: a scan is already running, perhaps with the old list.
            if (response as? HTTPURLResponse)?.statusCode == 409, attempt < 30 {
                try await Task.sleep(for: .seconds(1))
                continue
            }
            try Self.check(response, data, or: .connectionFailed)
            break
        }
        for _ in 0..<120 {
            guard await shareState(connection)?.scanning == true else { return }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    public func cancelShareScan(connection: SlskdConnection) async {
        guard let request = makeRequest(connection, path: "/api/v0/shares", method: "DELETE") else { return }
        _ = try? await session.data(for: request)
    }

    /// Stops the uploads of files from these shared folders.
    public func cancelUploads(from aliases: [String], connection: SlskdConnection) async {
        guard let request = makeRequest(connection, path: "/api/v0/transfers/uploads"), let (data, _) = try? await session.data(for: request),
              let users = try? JSONDecoder().decode([SlskdUserTransfers].self, from: data) else { return }
        for transfer in users.flatMap({ $0.directories ?? [] }).flatMap({ $0.files ?? [] })
        where !transfer.isCompleted && aliases.contains(where: { transfer.filename.hasPrefix($0 + "\\") }) {
            await remove(transfer, from: "uploads", connection: connection)
        }
    }

    private struct ShareState: Decodable { var scanPending: Bool, scanning: Bool }

    private func shareState(_ connection: SlskdConnection) async -> ShareState? {
        struct Application: Decodable { var shares: ShareState }
        guard let request = makeRequest(connection, path: "/api/v0/application"), let (data, _) = try? await session.data(for: request) else { return nil }
        return try? JSONDecoder().decode(Application.self, from: data).shares
    }

    /// `false` during an interruption between slskd and the Soulseek server.
    public func isLoggedIn(connection: SlskdConnection) async -> Bool {
        struct Server: Decodable { var isLoggedIn: Bool }
        guard var request = makeRequest(connection, path: "/api/v0/server") else { return false }
        request.timeoutInterval = 5
        guard let (data, _) = try? await session.data(for: request) else { return false }
        return (try? JSONDecoder().decode(Server.self, from: data))?.isLoggedIn == true
    }

    // MARK: - Helpers

    private static func escape(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private static func check(_ response: URLResponse, _ data: Data, or fallback: SoulseekError) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200...299).contains(status) else { return }
        let text = (try? JSONDecoder().decode(String.self, from: data)) ?? String(decoding: data.prefix(300), as: UTF8.self)
        throw text.isEmpty ? fallback : SoulseekError.server("\(text) (\(status))")
    }

    private func makeRequest(_ conn: SlskdConnection, path: String, method: String = "GET") -> URLRequest? {
        let host = conn.host.hasSuffix("/") ? String(conn.host.dropLast()) : conn.host
        guard let url = URL(string: host + path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue(conn.apiKey, forHTTPHeaderField: "X-API-Key")
        return request
    }
}

// MARK: - Best result picker

public enum SlskdPicker {
    public struct Scored: Codable, Equatable, Sendable {
        public var username: String
        public var file: SlskdFile
        public var score: Double
        public var freeSlots: Bool
        /// Format the file will be converted to.
        public var conversion: AudioPreference?
        /// Rank of the wanted format, then conversion: a criterion that comes before the score.
        var tier: Int
        /// What prevents being sure of the file: the user decides.
        public var doubt: String?
    }

    /// Rank of the format and conversion if any; `nil` if the format is not wanted.
    private static func placement(of ext: String, _ preferences: SoulseekSettings) -> (tier: Int, conversion: AudioPreference?)? {
        let formats = preferences.preferredFormats
        if formats.isEmpty { return (0, nil) }
        if let rank = formats.firstIndex(where: { $0.extensions.contains(ext) }) { return (rank * 2, nil) }
        guard preferences.convertsFormats,
              let rank = formats.firstIndex(where: { $0.substitutes.contains { $0.extensions.contains(ext) } }) else { return nil }
        return (rank * 2 + 1, formats[rank])
    }

    /// Every audio file found, the surest first, with what is wrong with each: nothing is left out.
    public static func hits(from responses: [SlskdPeerResponse], track: Track, preferences: SoulseekSettings) -> [SoulseekHit] {
        let found = responses.filter { !preferences.blockedUsers.contains($0.username) }.flatMap { peer in
            (peer.files ?? []).filter { AudioFormat.knownExtensions.contains($0.fileExtension) }.map { (peer, $0) }
        }
        let verdicts = TrackMatcher().verdicts(for: track, found.map { _, file in
            AudioCandidate(path: "/" + file.filename.replacingOccurrences(of: "\\", with: "/"), origin: .inbox, duration: file.length.map(Double.init))
        })
        let problems = TrackMatcher().problems(for: track, names: found.map(\.1.displayName))
        let artist = Set(TextNormalizer.tokens(TrackMatcher.artists(track.artist).first ?? track.artist))
        var seen: Set<String> = []
        return zip(found, zip(verdicts, problems)).compactMap { item, reading -> SoulseekHit? in
            let (peer, file) = item, (verdict, problem) = reading, place = placement(of: file.fileExtension, preferences)
            var warnings: [String] = []
            switch verdict {
            case .certain: break
            case _ where problem == .title: warnings.append(L("Different title or artist"))
            case _ where problem == .version: warnings.append(L("Possibly a different version"))
            case .review(L("Unreadable duration")), nil: break
            // The artist name is often only in the folder.
            case .review(L("Artist to confirm")) where artist.isSubset(of: TextNormalizer.tokens(file.filename)): break
            case .review(let reason): warnings.append(reason)
            }
            if place == nil { warnings.append(L("Unwanted format")) }
            let source = Scored(username: peer.username, file: file, score: Double(peer.uploadSpeed ?? 0), freeSlots: peer.hasFreeUploadSlot == true,
                                conversion: place?.conversion, tier: place?.tier ?? 90)
            var hit = SoulseekHit(source: source, warnings: warnings, speed: peer.uploadSpeed ?? 0, queue: peer.queueLength ?? 0)
            if !hit.isLossless, hit.bitrate > 0, hit.bitrate < preferences.minBitrate { hit.warnings.append(L("Bitrate too low")) }
            return seen.insert(hit.id).inserted ? hit : nil
        }
        .sorted {
            // A queue comes after an immediate upload of the same format.
            ($0.warnings.count, $0.source.tier, $0.source.freeSlots ? 0 : 1, -$0.speed, $0.id)
                < ($1.warnings.count, $1.source.tier, $1.source.freeSlots ? 0 : 1, -$1.speed, $1.id)
        }
    }

    /// Picks the best file among the results, according to format and bitrate preferences.
    public static func bestFile(
        from responses: [SlskdPeerResponse],
        track: Track,
        preferences: SoulseekSettings
    ) -> Scored? {
        ranked(from: responses, track: track, preferences: preferences).first
    }

    /// Accepted duration gap, in seconds, when the search was only about the title or the artist.
    static let strictGap = 3.0

    /// What ties a file to the track: 0 for the artist (folder or file name), 1 for the album (folder), `nil` otherwise.
    static func evidence(in file: SlskdFile, for track: Track) -> Int? {
        func phrase(_ text: String) -> String { " \(TextNormalizer.normalize(text)) " }
        let folders = file.filename.split(whereSeparator: { $0 == "\\" || $0 == "/" }).dropLast().map { phrase($0.replacingOccurrences(of: "_", with: " ")) }
        let title = phrase(track.title)
        let artists = ([track.artist] + TrackMatcher.artists(track.artist)).map(phrase).filter { $0 != "  " }
        if artists.contains(where: { artist in folders.contains { $0.contains(artist) } }) { return 0 }
        // In the file name, an artist that also appears in the title proves nothing.
        let name = phrase((file.displayName as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " "))
        if artists.contains(where: { name.contains($0) && !title.contains($0) }) { return 0 }
        // An album named after the track says nothing more than the title.
        let album = phrase(track.album.replacingOccurrences(of: #"\s*([-\(\[]\s*)?\b(single|ep)\b[\)\]]?\s*$"#, with: "", options: [.regularExpression, .caseInsensitive]))
        guard album != "  ", !title.contains(album) else { return nil }
        return folders.contains { $0.contains(album) } ? 1 : nil
    }

    /// Judges a file found by a broad search. `penalty` ranks doubts among themselves; `nil` if too few things match.
    static func judge(_ file: SlskdFile, for track: Track) -> (penalty: Int, doubt: String?)? {
        let evidence = evidence(in: file, for: track)
        let wanted = track.duration.flatMap { $0 > 0 ? $0 : nil }, length = file.length.flatMap { $0 > 0 ? Double($0) : nil }
        let doubt = lengthDoubt(length, for: track)
        guard let evidence else { return doubt == nil ? (6000, L("Artist to confirm")) : nil }
        guard let doubt else { return (evidence * 1000, nil) }
        guard let wanted, let length else { return (2000 + evidence * 1000, doubt) }
        return abs(length - wanted) <= 30 ? (4000 + evidence * 1000, doubt) : nil
    }

    /// `nil` when the duration confirms the track.
    public static func lengthDoubt(_ length: Double?, for track: Track) -> String? {
        guard let wanted = track.duration, wanted > 0, let length else { return L("Unknown duration") }
        return abs(length - wanted) <= strictGap ? nil : L("Different duration (\(TrackMatcher.format(length)) instead of \(TrackMatcher.format(wanted)))")
    }

    /// The best files in order, only one per user: each serves as a fallback for the previous one.
    /// `broad`: the search was only about the title or the artist. Doubtful files then follow the sure ones, with their `doubt`.
    /// `refused`: sizes of the files already rejected for this track.
    public static func ranked(
        from responses: [SlskdPeerResponse],
        track: Track,
        preferences: SoulseekSettings,
        extended: Bool = false,
        broad: Bool = false,
        refused: Set<Int64> = []
    ) -> [Scored] {
        var candidates: [Scored] = []
        let names = Array(Set(responses.flatMap { ($0.files ?? []).map(\.displayName) }))
        let wrong = Set(zip(names, TrackMatcher().problems(for: track, names: names, extended: extended)).filter { $0.1 != nil }.map(\.0))

        for peer in responses where !preferences.blockedUsers.contains(peer.username) {
            let freeSlots = peer.hasFreeUploadSlot == true
            for file in peer.files ?? [] {
                let ext = file.fileExtension
                guard AudioFormat.knownExtensions.contains(ext), !wrong.contains(file.displayName),
                      !(file.size.map(refused.contains) ?? false) else { continue }

                var score = 0.0, doubt: String?

                // The wanted format, otherwise an equivalent to convert, before moving to the next format.
                guard let place = placement(of: ext, preferences) else { continue }
                var tier = place.tier
                // A very long queue is no better than the next format.
                if !freeSlots, (peer.queueLength ?? 0) > 50 { tier += 100 }

                // Broad search: the duration and the folder must confirm the track.
                if broad {
                    guard let verdict = judge(file, for: track) else { continue }
                    tier += verdict.penalty
                    doubt = verdict.doubt
                }

                // Bitrate: lossless gets top marks, lossy scored by bitrate
                let isLossless = ["flac", "wav", "aiff", "aif"].contains(ext)
                if isLossless {
                    score += 5
                } else if let bitrate = file.bitRate {
                    if bitrate < preferences.minBitrate { continue }
                    score += Double(min(bitrate, 320)) / 64.0
                }

                // Duration match
                if let trackDuration = track.duration, let fileDuration = file.length, fileDuration > 0 {
                    let gap = Double(fileDuration) - trackDuration
                    if extended {
                        // An extended version lasts longer; beyond that, it is a whole mix.
                        if gap < -10 || gap > 420 { continue }
                    } else {
                        if abs(gap) > 30 { continue } // too different, skip
                        score += max(0, 3 - abs(gap) / 10)
                    }
                }

                // Free slots bonus
                if freeSlots { score += 2 }

                // Upload speed bonus
                if let speed = peer.uploadSpeed, speed > 0 {
                    score += min(1, Double(speed) / 1_000_000)
                }

                // Short queue bonus
                if let queue = peer.queueLength {
                    score += max(0, 1 - Double(queue) / 50)
                }

                candidates.append(Scored(username: peer.username, file: file, score: score, freeSlots: freeSlots,
                                         conversion: place.conversion, tier: tier, doubt: doubt))
            }
        }

        return best(candidates)
    }

    /// From best to worst, only one file per user.
    public static func best(_ candidates: [Scored]) -> [Scored] {
        var users: Set<String> = []
        return candidates.sorted { ($1.tier, $0.score) > ($0.tier, $1.score) }.filter { users.insert($0.username).inserted }
    }
}

/// A result of the manual search.
public struct SoulseekHit: Identifiable, Sendable {
    public var source: SlskdPicker.Scored
    /// What would have made the app hesitate or give up.
    public var warnings: [String]
    /// Bytes per second.
    public var speed: Int
    public var queue: Int

    public var id: String { "\(source.username)\n\(source.file.filename)" }
    public var name: String { source.file.displayName }
    public var folder: String {
        source.file.filename.split(whereSeparator: { $0 == "\\" || $0 == "/" }).dropLast().last.map(String.init) ?? ""
    }
    public var format: String { source.file.fileExtension.uppercased() }
    public var isLossless: Bool { ["FLAC", "WAV", "AIFF", "AIF"].contains(format) }
    public var size: Int64 { source.file.size ?? 0 }
    public var length: Int { source.file.length ?? 0 }
    /// In kbps, estimated from the size if the user does not announce it.
    public var bitrate: Int { source.file.bitRate ?? (length > 0 ? Int(size) * 8 / length / 1000 : 0) }
    /// An immediate upload first, then the shortest queues.
    public var wait: Int { source.freeSlots ? 0 : queue + 1 }
}
