import Foundation

public enum SoulseekError: LocalizedError {
    case notConfigured, connectionFailed, searchFailed, downloadFailed, invalidResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Soulseek n'est pas configuré. Renseigne l'adresse et la clé API de slskd dans les réglages."
        case .connectionFailed: "Impossible de joindre slskd. Vérifie qu'il tourne et que l'adresse est correcte."
        case .searchFailed: "La recherche Soulseek a échoué."
        case .downloadFailed: "Le téléchargement Soulseek a échoué."
        case .invalidResponse: "Réponse inattendue de slskd."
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
    public var autoDownload = false

    public init() {}
}

// MARK: - API response models

public struct SlskdSearchResponse: Decodable, Sendable {
    public var id: String
    public var searchText: String?
    public var state: String?
    public var responses: [SlskdPeerResponse]?

    /// slskd combine les états, par exemple « Completed, TimedOut ».
    public var isCompleted: Bool { state?.contains("Completed") == true }

    enum CodingKeys: String, CodingKey {
        case id, searchText, state, responses
    }
}

public struct SlskdPeerResponse: Decodable, Sendable {
    public var username: String
    public var files: [SlskdFile]?
    public var hasFreeUploadSlot: Bool?
    public var uploadSpeed: Int?
    public var queueLength: Int?
}

public struct SlskdFile: Decodable, Sendable {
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
        (filename as NSString).lastPathComponent
    }
}

public struct SlskdTransfer: Decodable, Sendable {
    public var username: String?
    public var filename: String?
    public var state: String?
    public var bytesTransferred: Int64?
    public var size: Int64?
    public var percentComplete: Double?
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
        guard (response as? HTTPURLResponse)?.statusCode == 200 || (response as? HTTPURLResponse)?.statusCode == 201 else {
            throw SoulseekError.searchFailed
        }
        guard let result = try? JSONDecoder().decode(SlskdSearchResponse.self, from: data) else {
            throw SoulseekError.invalidResponse
        }
        return result.id
    }

    public func searchResults(_ searchID: String, connection: SlskdConnection) async throws -> SlskdSearchResponse {
        guard let request = makeRequest(connection, path: "/api/v0/searches/\(searchID)?includeResponses=true") else {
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
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let peer = username.addingPercentEncoding(withAllowedCharacters: allowed),
              var request = makeRequest(connection, path: "/api/v0/transfers/downloads/\(peer)", method: "POST") else {
            throw SoulseekError.connectionFailed
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(files)
        let (_, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw SoulseekError.downloadFailed }
    }

    // MARK: - Helpers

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
    public struct Scored: Sendable {
        public var username: String
        public var file: SlskdFile
        public var score: Double
        public var freeSlots: Bool
    }

    /// Choisit le meilleur fichier parmi les résultats, selon les préférences de format et de débit.
    public static func bestFile(
        from responses: [SlskdPeerResponse],
        track: Track,
        preferences: SoulseekSettings
    ) -> Scored? {
        let formatOrder = Dictionary(uniqueKeysWithValues: preferences.preferredFormats.enumerated().map { ($1, $0) })
        var candidates: [Scored] = []

        for peer in responses {
            let freeSlots = peer.hasFreeUploadSlot == true
            for file in peer.files ?? [] {
                let ext = file.fileExtension
                guard AudioFormat.knownExtensions.contains(ext) else { continue }

                var score = 0.0

                // Format preference: preferred formats get a bonus, ordered by preference
                let matchedPref = preferences.preferredFormats.first { $0.extensions.contains(ext) }
                if let pref = matchedPref, let rank = formatOrder[pref] {
                    score += Double(10 - rank)
                } else if matchedPref == nil && !preferences.preferredFormats.isEmpty {
                    continue // skip formats not in preferences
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
                    let gap = abs(Double(fileDuration) - trackDuration)
                    if gap > 30 { continue } // too different, skip
                    score += max(0, 3 - gap / 10)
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

                candidates.append(Scored(username: peer.username, file: file, score: score, freeSlots: freeSlots))
            }
        }

        return candidates.max(by: { $0.score < $1.score })
    }
}
