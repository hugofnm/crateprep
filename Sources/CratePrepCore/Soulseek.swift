import Foundation

public enum SoulseekError: LocalizedError {
    case notConfigured, connectionFailed, searchFailed, downloadFailed, invalidResponse
    /// Refus de slskd, avec son message.
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Soulseek n'est pas configuré. Renseigne l'adresse et la clé API de slskd dans les réglages."
        case .connectionFailed: "Impossible de joindre slskd. Vérifie qu'il tourne et que l'adresse est correcte."
        case .searchFailed: "La recherche Soulseek a échoué."
        case .downloadFailed: "Le téléchargement Soulseek a échoué."
        case .invalidResponse: "Réponse inattendue de slskd."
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
    /// Prend un format équivalent et le convertit quand personne n'a le format voulu.
    public var convertsFormats = true
    /// Allège les fichiers sans perte téléchargés.
    public var losslessQuality = LosslessQuality.compatible
    /// Débit des MP3 et AAC créés par conversion.
    public var conversionBitrate = 320
    /// Un MP3 regonflé en FLAC ou AIFF est écarté si un autre utilisateur a mieux.
    public var rejectsFakes = true
    public var autoDownload = false
    /// Cherche à nouveau, une fois par jour, les morceaux introuvables.
    public var retriesDaily = true
    /// Bloque celui qui a envoyé un faux « sans perte » que l'utilisateur refuse.
    public var blocksFakeSenders = true
    /// Utilisateurs dont on ne veut plus rien.
    public var blockedUsers: [String] = []
    /// Recherches lancées en même temps.
    public var maxSearches = 3
    /// Téléchargements demandés en même temps, file d'attente des autres utilisateurs comprise.
    public var maxDownloads = 3
    /// Secondes entre deux lancements, pour les recherches comme pour les téléchargements.
    public var cooldown = 5
    /// Minutes passées dans la file d'un utilisateur avant d'en essayer un autre.
    public var queueTimeout = 3
    /// Utilisateurs essayés avant d'abandonner un morceau.
    public var maxSources = 5
    public var cacheFolder = URL.cachesDirectory.appendingPathComponent("CratePrep").path
    /// Partage un dossier tampon, complété jusqu'à `bufferCount` fichiers.
    public var sharesBuffer = true
    public var bufferFolder = URL.applicationSupportDirectory.appendingPathComponent("CratePrep/Dossier tampon").path
    public var bufferCount = 15
    /// Dossier personnel partagé en plus, si on le choisit.
    public var sharedFolder: String?

    public init() {}

    public var conversionRules: ConversionRules {
        ConversionRules(formats: convertsFormats ? preferredFormats : [], lossless: losslessQuality, bitrate: conversionBitrate)
    }

    /// Un réglage absent d'une ancienne sauvegarde prend sa valeur par défaut.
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
        sharedFolder = try box.decodeIfPresent(String.self, forKey: .sharedFolder)
    }
}

/// Limite le nombre d'opérations simultanées et espace leurs départs.
public struct LaunchGate: Sendable {
    private var lastStart: Date?

    public init() {}

    /// Réserve un départ s'il est permis maintenant.
    public mutating func start(active: Int, limit: Int, cooldown: Int, now: Date = Date()) -> Bool {
        guard active < limit else { return false }
        if let lastStart, now.timeIntervalSince(lastStart) < Double(cooldown) { return false }
        lastStart = now
        return true
    }
}

public enum SoulseekQuery {
    /// Recherches à essayer dans l'ordre : le titre complet, puis sans les mentions qui bloquent souvent la recherche.
    public static func variants(for track: Track) -> [String] {
        let full = clean("\(track.artist) \(track.title)")
        // Un remix reste indiqué : sans lui, on trouverait un autre morceau.
        let title = track.title
            .replacingOccurrences(of: #"[\(\[][^\)\]]*\b(feat|ft|featuring|with|radio edit|original mix|remaster(ed)?)\b[^\)\]]*[\)\]]"#,
                                  with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s-\s.*\b(radio edit|original mix|remaster(ed)?)\b.*$"#,
                                  with: " ", options: [.regularExpression, .caseInsensitive])
        let artist = track.artist.replacingOccurrences(of: #"(\s*[,&]\s|\s(feat|ft)\b\.?).*$"#, with: " ",
                                                       options: [.regularExpression, .caseInsensitive])
        let short = clean("\(artist) \(title)")
        return short.isEmpty || short == full ? [full] : [full, short]
    }

    /// Recherche de la version longue, `nil` si le titre en désigne déjà une.
    public static func extended(for track: Track) -> String? {
        Track.isExtended(track.title) ? nil : variants(for: track).last.map { "\($0) extended" }
    }

    /// Sur Soulseek, un mot précédé d'un tiret est exclu de la recherche.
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
    /// Fichiers reçus jusqu'ici, connu avant la fin de la recherche.
    public var fileCount: Int?

    /// slskd combine les états, par exemple « Completed, TimedOut ».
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
        // Les chemins Soulseek suivent la forme de Windows.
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
    /// Octets par seconde.
    public var averageSpeed: Double?
    public var placeInQueue: Int?
    /// Motif de l'échec.
    public var exception: String?

    /// slskd combine les états, par exemple « Completed, Rejected ».
    public var isCompleted: Bool { state.contains("Completed") }
    public var isSucceeded: Bool { isCompleted && state.contains("Succeeded") }
    public var isInProgress: Bool { state.contains("InProgress") }

    public var failureReason: String {
        let text = exception ?? ""
        func has(_ words: String) -> Bool { text.localizedCaseInsensitiveContains(words) }
        if has("share") && !has("shared file") { return "refusé, il faut partager des fichiers (« \(text) »)" }
        if has("too many") { return "refusé, trop de demandes (« \(text) »)" }
        if has("connection closed") || has("connection reset") { return "connexion coupée par l'utilisateur" }
        if state.contains("Rejected") { return "refusé (« \(text) »)" }
        if state.contains("TimedOut") || has("timed out") { return "l'utilisateur ne répond pas" }
        return text.isEmpty ? state : text
    }
}

/// slskd range les transferts par utilisateur, puis par dossier.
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
        // slskd joint d'abord l'utilisateur, ce qui peut être long.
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

    /// Annule le transfert et l'efface de la liste de slskd. Un fichier déjà terminé reste sur le disque.
    public func removeDownload(_ transfer: SlskdTransfer, connection: SlskdConnection) async {
        let path = "/api/v0/transfers/downloads/\(Self.escape(transfer.username))/\(transfer.id)"
        // Un transfert en cours doit d'abord être annulé, puis effacé.
        for _ in 0..<(transfer.isCompleted ? 1 : 2) {
            guard let request = makeRequest(connection, path: "\(path)?remove=true", method: "DELETE") else { return }
            _ = try? await session.data(for: request)
        }
    }

    /// `false` pendant une coupure entre slskd et le serveur Soulseek.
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
        /// Format dans lequel le fichier sera converti.
        public var conversion: AudioPreference?
        /// Rang du format voulu, puis conversion : un critère passe avant la note.
        var tier: Int
    }

    /// Rang du format et conversion éventuelle ; `nil` si le format n'est pas voulu.
    private static func placement(of ext: String, _ preferences: SoulseekSettings) -> (tier: Int, conversion: AudioPreference?)? {
        let formats = preferences.preferredFormats
        if formats.isEmpty { return (0, nil) }
        if let rank = formats.firstIndex(where: { $0.extensions.contains(ext) }) { return (rank * 2, nil) }
        guard preferences.convertsFormats,
              let rank = formats.firstIndex(where: { $0.substitutes.contains { $0.extensions.contains(ext) } }) else { return nil }
        return (rank * 2 + 1, formats[rank])
    }

    /// Tous les fichiers audio trouvés, les plus sûrs d'abord, avec ce qui cloche pour chacun : rien n'est écarté.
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
            case _ where problem == .title: warnings.append("Titre ou artiste différent")
            case _ where problem == .version: warnings.append("Version peut-être différente")
            case .review("Durée illisible"), nil: break
            // Le nom d'artiste est souvent dans le dossier seulement.
            case .review("Artiste à confirmer") where artist.isSubset(of: TextNormalizer.tokens(file.filename)): break
            case .review(let reason): warnings.append(reason)
            }
            if place == nil { warnings.append("Format non voulu") }
            let source = Scored(username: peer.username, file: file, score: Double(peer.uploadSpeed ?? 0), freeSlots: peer.hasFreeUploadSlot == true,
                                conversion: place?.conversion, tier: place?.tier ?? 90)
            var hit = SoulseekHit(source: source, warnings: warnings, speed: peer.uploadSpeed ?? 0, queue: peer.queueLength ?? 0)
            if !hit.isLossless, hit.bitrate > 0, hit.bitrate < preferences.minBitrate { hit.warnings.append("Débit trop bas") }
            return seen.insert(hit.id).inserted ? hit : nil
        }
        .sorted {
            // Une file d'attente passe après un envoi immédiat du même format.
            ($0.warnings.count, $0.source.tier, $0.source.freeSlots ? 0 : 1, -$0.speed, $0.id)
                < ($1.warnings.count, $1.source.tier, $1.source.freeSlots ? 0 : 1, -$1.speed, $1.id)
        }
    }

    /// Choisit le meilleur fichier parmi les résultats, selon les préférences de format et de débit.
    public static func bestFile(
        from responses: [SlskdPeerResponse],
        track: Track,
        preferences: SoulseekSettings
    ) -> Scored? {
        ranked(from: responses, track: track, preferences: preferences).first
    }

    /// Les meilleurs fichiers dans l'ordre, un seul par utilisateur : chacun sert de recours au précédent.
    public static func ranked(
        from responses: [SlskdPeerResponse],
        track: Track,
        preferences: SoulseekSettings,
        extended: Bool = false
    ) -> [Scored] {
        var candidates: [Scored] = []
        let names = Array(Set(responses.flatMap { ($0.files ?? []).map(\.displayName) }))
        let wrong = Set(zip(names, TrackMatcher().problems(for: track, names: names, extended: extended)).filter { $0.1 != nil }.map(\.0))

        for peer in responses where !preferences.blockedUsers.contains(peer.username) {
            let freeSlots = peer.hasFreeUploadSlot == true
            for file in peer.files ?? [] {
                let ext = file.fileExtension
                guard AudioFormat.knownExtensions.contains(ext), !wrong.contains(file.displayName) else { continue }

                var score = 0.0

                // Le format voulu, sinon un équivalent à convertir, avant de passer au format suivant.
                guard let place = placement(of: ext, preferences) else { continue }
                var tier = place.tier
                // Une très longue file d'attente ne vaut pas mieux que le format suivant.
                if !freeSlots, (peer.queueLength ?? 0) > 50 { tier += 100 }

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
                        // Une version longue dure plus longtemps ; au-delà, c'est un mix entier.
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
                                         conversion: place.conversion, tier: tier))
            }
        }

        var users: Set<String> = []
        return candidates.sorted { ($1.tier, $0.score) > ($0.tier, $1.score) }.filter { users.insert($0.username).inserted }
    }
}

/// Un résultat de la recherche manuelle.
public struct SoulseekHit: Identifiable, Sendable {
    public var source: SlskdPicker.Scored
    /// Ce qui aurait fait hésiter ou renoncer l'app.
    public var warnings: [String]
    /// Octets par seconde.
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
    /// En kbps, estimé d'après la taille si l'utilisateur ne l'annonce pas.
    public var bitrate: Int { source.file.bitRate ?? (length > 0 ? Int(size) * 8 / length / 1000 : 0) }
    /// Un envoi immédiat d'abord, puis les files les plus courtes.
    public var wait: Int { source.freeSlots ? 0 : queue + 1 }
}
