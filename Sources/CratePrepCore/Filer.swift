import Foundation

public enum FilingError: LocalizedError {
    case sourceMissing, notEnoughSpace, copyMismatch, artworkUnavailable

    public var errorDescription: String? {
        switch self {
        case .sourceMissing: "Le fichier d'origine a disparu."
        case .notEnoughSpace: "Plus assez de place dans le dossier de destination."
        case .artworkUnavailable: "Jaquette impossible à télécharger. Vérifie ta connexion, puis réessaie."
        case .copyMismatch: "La copie ne correspond pas à l'original. Vérifie la clé."
        }
    }
}

/// Ajoute les métadonnées puis range les fichiers, un par un.
public actor Filer {
    private let session: URLSession
    private var artwork: [String: [UInt8]] = [:]

    public init(session: URLSession = .shared) { self.session = session }

    /// Range un fichier et renvoie son nom final. L'original n'est mis à la corbeille qu'après relecture de la copie.
    public func file(_ source: URL, track: Track, into folder: URL, trashOriginal: Bool) async throws -> String {
        let manager = FileManager.default
        guard manager.fileExists(atPath: source.path) else { throw FilingError.sourceMissing }
        // Déjà au bon endroit : rien à copier.
        let root = folder.resolvingSymlinksInPath().path + "/", sourcePath = source.resolvingSymlinksInPath().path
        if sourcePath.hasPrefix(root) { return String(sourcePath.dropFirst(root.count)) }
        let original = [UInt8](try Data(contentsOf: source))
        // Le contrôle passe avant tout : un fichier tronqué ne doit pas remplacer un bon téléchargement.
        guard AudioFormat.detect(original) != nil else { throw TagError.unsupported }
        let cover = try await cover(for: track)
        let (bytes, format) = try TagWriter.tagged(original, values: TagValues(track: track, jpegArtwork: cover))

        let check = manager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(format.fileExtension)")
        defer { try? manager.removeItem(at: check) }
        try Data(bytes).write(to: check)
        try AudioScanner.verifyPlayable(check)

        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            Self.removeSidecars(of: [folder])
        }
        let space = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space, space < bytes.count + 5_000_000 { throw FilingError.notEnoughSpace }

        let existing = folder.appendingPathComponent(FileNaming.fileName(for: track, extension: format.fileExtension))
        if manager.contentsEqual(atPath: existing.path, andPath: check.path) {
            if trashOriginal { try? manager.trashItem(at: source, resultingItemURL: nil) }
            return existing.lastPathComponent
        }

        let partial = folder.appendingPathComponent(".crateprep-\(UUID().uuidString.prefix(8)).tmp")
        do {
            try Self.write(bytes, to: partial)
            guard try Self.readBack(partial) == Data(bytes) else { throw FilingError.copyMismatch }
            let destination = Self.freeName(for: track, extension: format.fileExtension, in: folder)
            try manager.moveItem(at: partial, to: destination)
            Self.removeSidecars(of: [partial, destination])
            if trashOriginal, source.standardizedFileURL != destination.standardizedFileURL {
                // Si la corbeille refuse, l'original reste en place : rien n'est perdu.
                try? manager.trashItem(at: source, resultingItemURL: nil)
            }
            return destination.lastPathComponent
        } catch {
            try? manager.removeItem(at: partial)
            Self.removeSidecars(of: [partial])
            throw error
        }
    }

    /// Sans réseau, mieux vaut réessayer plus tard que ranger un morceau sans jaquette.
    /// Si Apple répond mais n'a pas d'image, le morceau est rangé quand même.
    private func cover(for track: Track) async throws -> [UInt8]? {
        guard let url = track.artworkURL(size: 800) else { return nil }
        if let cached = artwork[url.absoluteString] { return cached }
        for attempt in 0..<2 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            guard let (data, response) = try? await session.data(from: url) else { continue }
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.starts(with: [0xFF, 0xD8]) else { return nil }
            if artwork.count > 100 { artwork.removeAll() }
            artwork[url.absoluteString] = [UInt8](data)
            return [UInt8](data)
        }
        throw FilingError.artworkUnavailable
    }

    private static func write(_ bytes: [UInt8], to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(bytes))
        // Force l'écriture sur la clé, et pas seulement dans son cache.
        if fcntl(handle.fileDescriptor, F_FULLFSYNC) == -1 { try handle.synchronize() }
    }

    private static func readBack(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        return try handle.readToEnd() ?? Data()
    }

    /// Ne remplace jamais un fichier existant.
    private static func freeName(for track: Track, extension ext: String, in folder: URL) -> URL {
        let name = FileNaming.fileName(for: track, extension: ext)
        let stem = (name as NSString).deletingPathExtension
        var url = folder.appendingPathComponent(name)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(stem) (\(number)).\(ext)")
            number += 1
        }
        return url
    }

    /// En FAT32, macOS range les attributs étendus dans des fichiers « ._ » que les platines affichent comme des morceaux.
    private static func removeSidecars(of urls: [URL]) {
        for url in urls {
            for name in ["com.apple.provenance", "com.apple.quarantine"] { removexattr(url.path, name, 0) }
            let sidecar = url.deletingLastPathComponent().appendingPathComponent("._\(url.lastPathComponent)")
            if FileManager.default.fileExists(atPath: sidecar.path) { try? FileManager.default.removeItem(at: sidecar) }
        }
    }
}
