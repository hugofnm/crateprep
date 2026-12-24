import CoreGraphics
import Foundation
import ImageIO

/// Trouve la jaquette d'un morceau : le service de la playlist d'abord, puis Deezer, Apple Music et Spotify.
actor ArtworkFinder {
    private let session: URLSession
    private let deezer: DeezerClient
    private var cache: [String: [UInt8]] = [:]

    init(session: URLSession) {
        self.session = session
        deezer = DeezerClient(session: session)
    }

    /// `nil` si personne n'a d'image. Une panne de réseau lève une erreur : mieux vaut réessayer plus tard.
    func cover(for track: Track) async throws -> (jpeg: [UInt8], source: String)? {
        var offline = false
        let sources: [(name: String, find: () async throws -> URL?)] = [
            ("la playlist", { track.artworkURL(size: 640) }),
            ("Deezer", { await self.deezerCover(track) }),
            ("Apple Music", { try await self.appleCover(track) }),
            ("Spotify", { try await self.spotifyCover(track) }),
        ]
        for source in sources {
            do {
                guard let url = try await source.find() else { continue }
                if let jpeg = try await image(url) { return (jpeg, source.name) }
            } catch is CancellationError { throw CancellationError() } catch { offline = true }
        }
        if offline { throw FilingError.artworkUnavailable }
        return nil
    }

    private func image(_ url: URL) async throws -> [UInt8]? {
        if let cached = cache[url.absoluteString] { return cached }
        guard let data = try await get(url), let jpeg = CoverImage.normalized(data) else { return nil }
        if cache.count > 100 { cache.removeAll() }
        cache[url.absoluteString] = jpeg
        return jpeg
    }

    private func get(_ url: URL) async throws -> Data? {
        for attempt in 0..<2 {
            do {
                let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 15))
                return (response as? HTTPURLResponse)?.statusCode == 200 ? data : nil
            } catch {
                if attempt == 1 { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
        return nil
    }

    private func deezerCover(_ track: Track) async -> URL? {
        var bare = track
        bare.artworkTemplate = nil
        return await deezer.identify([bare], known: [:]).first?.artworkURL(size: 640)
    }

    private struct SearchResponse: Decodable { var results: [SearchSong] }
    private struct SearchSong: Decodable {
        var trackName: String?
        var artistName: String?
        var trackTimeMillis: Double?
        var artworkUrl100: String?
    }

    private func appleCover(_ track: Track) async throws -> URL? {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [.init(name: "term", value: "\(track.artist) \(track.title)"), .init(name: "entity", value: "song"),
                                 .init(name: "country", value: "fr"), .init(name: "limit", value: "10")]
        guard let data = try await get(components.url!), let found = try? JSONDecoder().decode(SearchResponse.self, from: data) else { return nil }
        let target = ComparableTrack(track)
        let match = found.results.first { song in
            let candidate = Track(songID: "", title: song.trackName ?? "", artist: song.artistName ?? "", duration: song.trackTimeMillis.map { $0 / 1000 })
            return ComparableTrack(candidate).compare(to: target) == .same
        }
        return match?.artworkUrl100.flatMap { URL(string: $0.replacingOccurrences(of: "100x100", with: "640x640")) }
    }

    /// Spotify ne permet pas de recherche sans compte : seulement pour les morceaux qui en viennent.
    private func spotifyCover(_ track: Track) async throws -> URL? {
        struct Embed: Decodable { var thumbnail_url: String? }
        guard track.songID.hasPrefix("spotify:") else { return nil }
        let page = "https://open.spotify.com/track/\(track.songID.dropFirst("spotify:".count))"
        var components = URLComponents(string: "https://open.spotify.com/oembed")!
        components.queryItems = [.init(name: "url", value: page)]
        guard let data = try await get(components.url!) else { return nil }
        return (try? JSONDecoder().decode(Embed.self, from: data))?.thumbnail_url.flatMap(URL.init)
    }
}

enum CoverImage {
    /// JPEG simple, lisible partout : 640 pixels au plus, non progressif, RVB, sans Exif ni profil.
    static func normalized(_ data: Data, side: Int = 640) -> [UInt8]? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(area)
        context.draw(image, in: area)
        let output = NSMutableData()
        guard let flat = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, flat, [kCGImageDestinationLossyCompressionQuality: 0.9,
                                                       kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false]] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return withoutMetadata([UInt8](output as Data))
    }

    /// Retire les segments APP1 à APP15 et les commentaires.
    static func withoutMetadata(_ b: [UInt8]) -> [UInt8]? {
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var out: [UInt8] = [0xFF, 0xD8]
        var i = 2
        while i + 4 <= b.count, b[i] == 0xFF {
            let marker = b[i + 1]
            if marker == 0xDA { return out + b[i...] }
            let end = i + 2 + b.be16(i + 2)
            guard end <= b.count else { return nil }
            if !(0xE1...0xEF).contains(marker), marker != 0xFE { out += b[i..<end] }
            i = end
        }
        return nil
    }
}
