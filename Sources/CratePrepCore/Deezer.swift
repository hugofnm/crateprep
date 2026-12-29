import Foundation

public enum DeezerDownloadError: LocalizedError {
    case notFound, rateLimited, serviceUnavailable, networkError
    case notAvailable, noDownloadURL
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .notFound: L("Track not found on Deezer.")
        case .rateLimited: L("Rate limit reached. Try again in a moment.")
        case .serviceUnavailable: L("The download service is unavailable. Try again later.")
        case .networkError: L("Connection failed.")
        case .notAvailable: L("FLAC is not available for this track.")
        case .noDownloadURL: L("The service did not return a download link.")
        case .invalidResponse(let detail): L("Unexpected response: \(detail)")
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .serviceUnavailable, .networkError, .noDownloadURL, .invalidResponse: true
        case .notFound, .notAvailable: false
        }
    }
}

public enum DeezerQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    case flac, mp3_320

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .flac: "FLAC Hi-Fi"
        case .mp3_320: "MP3 320 kbps"
        }
    }

    var bitrateParam: String {
        switch self {
        case .flac: " -b FLAC"
        case .mp3_320: " -b 320"
        }
    }

    public var fileExtension: String {
        switch self {
        case .flac: "flac"
        case .mp3_320: "mp3"
        }
    }
}

public struct DeezerSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var quality = DeezerQuality.flac
    public var maxDownloads = 1

    public init() {}

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try box.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        quality = try box.decodeIfPresent(DeezerQuality.self, forKey: .quality) ?? quality
        maxDownloads = try box.decodeIfPresent(Int.self, forKey: .maxDownloads) ?? maxDownloads
    }
}

// MARK: - Deezer public API search result

public struct DeezerSearchResult: Sendable {
    public var trackId: Int
    public var title: String
    public var artist: String
    public var album: String
    public var duration: Int
    public var coverUrl: String?
    public var deezerLink: String
}

// MARK: - Client

public actor DeezerDownloadClient {
    private let session: URLSession
    private static let searchBase = "https://api.deezer.com"
    private static let downloadBase = "https://deemixweb.com"
    private static let userAgent = "CratePrep/1.2"

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Searches the Deezer public API for a track. Cleans up separators and strips version labels that differ between services.
    public func search(artist: String, title: String) async throws -> [DeezerSearchResult] {
        let query = Self.query(artist: artist, title: title)
        var components = URLComponents(string: "\(Self.searchBase)/search")!
        components.queryItems = [.init(name: "q", value: query), .init(name: "limit", value: "25")]
        guard let url = components.url else { throw DeezerDownloadError.networkError }
        let request = URLRequest(url: url, timeoutInterval: 20)
        let (data, response) = try await checked(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.httpError(status) }

        struct Artist: Decodable { var name: String? }
        struct Album: Decodable { var title: String?; var cover_big: String? }
        struct Hit: Decodable { var id: Int; var title: String?; var duration: Int?; var artist: Artist?; var album: Album?; var link: String? }
        struct Failure: Decodable { var code: Int? }
        struct Response: Decodable { var data: [Hit]?; var error: Failure? }

        let parsed = try? JSONDecoder().decode(Response.self, from: data)
        // Deezer reports an exceeded quota with a status of 200.
        if parsed?.error?.code == 4 { throw DeezerDownloadError.rateLimited }
        guard let parsed, let hits = parsed.data, !hits.isEmpty else {
            throw DeezerDownloadError.notFound
        }
        return hits.map { hit in
            DeezerSearchResult(
                trackId: hit.id,
                title: hit.title ?? "?",
                artist: hit.artist?.name ?? "?",
                album: hit.album?.title ?? "",
                duration: hit.duration ?? 0,
                coverUrl: hit.album?.cover_big,
                deezerLink: hit.link ?? "https://www.deezer.com/track/\(hit.id)"
            )
        }
    }

    /// Finds the best match for a track among the search results.
    public nonisolated func bestMatch(for track: Track, in results: [DeezerSearchResult]) -> DeezerSearchResult? {
        let target = ComparableTrack(track)
        if let exact = results.first(where: { result in
            let candidate = Track(songID: "", title: result.title, artist: result.artist, album: result.album,
                                  duration: Double(result.duration))
            return ComparableTrack(candidate).compare(to: target) == .same
        }) { return exact }
        return results.first
    }

    /// Requests a download URL from deemixweb.com for a Deezer track.
    public func requestDownload(trackLink: String, quality: DeezerQuality) async throws -> URL {
        guard let url = URL(string: "\(Self.downloadBase)/process") else { throw DeezerDownloadError.networkError }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(["link": trackLink, "bitrate": quality.bitrateParam])
        let (data, response) = try await checked(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.httpError(status) }

        struct ProcessResponse: Decodable { var success: Bool?; var download_url: String?; var error: String?; var message: String? }
        guard let parsed = try? JSONDecoder().decode(ProcessResponse.self, from: data) else {
            throw DeezerDownloadError.invalidResponse(L("unreadable response"))
        }
        if let error = parsed.error, !error.isEmpty { throw Self.apiError(error) }
        guard parsed.success == true, let path = parsed.download_url, !path.isEmpty else {
            throw DeezerDownloadError.noDownloadURL
        }
        guard let downloadURL = URL(string: "\(Self.downloadBase)\(path)") else {
            throw DeezerDownloadError.invalidResponse(L("invalid download link"))
        }
        return downloadURL
    }

    /// Downloads a file from the download URL to a local path.
    public func download(_ downloadURL: URL, to destination: URL, progress: @Sendable (Int64, Int64) -> Void) async throws {
        var request = URLRequest(url: downloadURL, timeoutInterval: 600)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let asyncBytes: URLSession.AsyncBytes, response: URLResponse
        do { (asyncBytes, response) = try await session.bytes(for: request) } catch { throw Self.transportError(error) }
        // Otherwise an error page would be saved as a track.
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.httpError(status) }
        let total = (response as? HTTPURLResponse).flatMap { Int64($0.value(forHTTPHeaderField: "Content-Length") ?? "") } ?? 0
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(65536)
        var bytes = asyncBytes.makeAsyncIterator()
        func next() async throws -> UInt8? {
            do { return try await bytes.next() } catch { throw Self.transportError(error) }
        }
        while let byte = try await next() {
            buffer.append(byte)
            if buffer.count >= 65536 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                progress(received, total)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
            progress(received, total)
        }
    }

    // MARK: - Helpers

    private func checked(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch { throw Self.transportError(error) }
    }

    private static func transportError(_ error: Error) -> Error {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
        return DeezerDownloadError.networkError
    }

    /// Whole words only: "Edith" and "Mixtape" are not version labels.
    static func query(artist: String, title: String) -> String {
        let title = title.replacingOccurrences(of: #"\b(remix|edit|mix|remaster(ed)?|version)\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
        return "\(artist) \(title)".replacingOccurrences(of: #"[,&()]"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func httpError(_ status: Int) -> DeezerDownloadError {
        if status == 429 { return .rateLimited }
        if status == 503 { return .serviceUnavailable }
        if status == 404 { return .notFound }
        return .invalidResponse("HTTP \(status)")
    }

    static func apiError(_ error: String) -> DeezerDownloadError {
        let lower = error.lowercased()
        // Not just "rate", which is also in "bitrate".
        if lower.contains("rate limit") || lower.contains("too many") { return .rateLimited }
        if lower.contains("flac") { return .notAvailable }
        if lower.contains("not found") || lower.contains("not available") { return .notFound }
        if lower.contains("unavailable") { return .serviceUnavailable }
        return .invalidResponse(error)
    }
}
