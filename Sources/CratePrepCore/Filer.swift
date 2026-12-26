import Foundation

public enum FilingError: LocalizedError {
    case sourceMissing, notEnoughSpace, copyMismatch, artworkUnavailable, conversionFailed, trashEmptied, nameTaken

    public var errorDescription: String? {
        switch self {
        case .sourceMissing: "Le fichier d'origine a disparu."
        case .notEnoughSpace: "Plus assez de place dans le dossier de destination."
        case .artworkUnavailable: "Jaquette impossible à télécharger. Vérifie ta connexion, puis réessaie."
        case .conversionFailed: "La conversion du fichier a échoué."
        case .trashEmptied: "L'ancien fichier n'est plus dans la corbeille."
        case .nameTaken: "Un autre fichier a pris le nom de l'ancien."
        case .copyMismatch: "La copie ne correspond pas à l'original. Vérifie la clé."
        }
    }
}

/// Ajoute les métadonnées puis range les fichiers, un par un.
public actor Filer {
    private let artwork: ArtworkFinder?

    /// `findsCovers` à `false` évite tout accès au réseau.
    public init(session: URLSession = .shared, findsCovers: Bool = true) {
        artwork = findsCovers ? ArtworkFinder(session: session) : nil
    }

    /// Range un fichier et renvoie son nom final. L'original n'est mis à la corbeille qu'après relecture de la copie.
    /// - `rules` : format et qualité voulus. Par défaut, rien n'est converti.
    /// - `permanently` : supprime l'original au lieu de le mettre à la corbeille.
    /// - `replacing` : fichier déjà rangé que celui-ci remplace ; il part à la corbeille. Ce peut être `source` lui-même, pour le refaire.
    /// - `note` : reçoit ce qui mérite d'être écrit dans le journal.
    public func file(_ source: URL, track: Track, into folder: URL, trashOriginal: Bool, permanently: Bool = false, rules: ConversionRules = ConversionRules(),
                     replacing old: URL? = nil, note: @Sendable (String) -> Void = { _ in },
                     trashed: @Sendable (URL) -> Void = { _ in }) async throws -> String {
        let manager = FileManager.default
        guard manager.fileExists(atPath: source.path) else { throw FilingError.sourceMissing }
        let rebuild = old?.standardizedFileURL == source.standardizedFileURL
        // Déjà au bon endroit : rien à copier.
        let root = folder.resolvingSymlinksInPath().path + "/", sourcePath = source.resolvingSymlinksInPath().path
        if !rebuild, sourcePath.hasPrefix(root) { return String(sourcePath.dropFirst(root.count)) }
        var original = [UInt8](try Data(contentsOf: source))
        // Le contrôle passe avant tout : un fichier tronqué ne doit pas remplacer un bon téléchargement.
        guard let found = AudioFormat.detect(original) else { throw TagError.unsupported }
        let cover = try await artwork?.cover(for: track)
        if let cover { note("jaquette trouvée via \(cover.source)") } else { note("aucune jaquette trouvée") }
        // L'extension peut mentir, et la conversion s'y fie.
        let input = manager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(found.fileExtension)")
        defer { try? manager.removeItem(at: input) }
        try Data(original).write(to: input)
        try AudioScanner.verifyPlayable(input)
        let target = AudioConverter.target(for: found, isALAC: try AudioConverter.isALAC(input), preferences: rules.formats)
        if try target != nil || AudioConverter.exceeds(input, rules.lossless) {
            let converted = try AudioConverter.convert(input, to: target ?? found, rules: rules)
            defer { try? manager.removeItem(at: converted) }
            let before = original.count
            original = [UInt8](try Data(contentsOf: converted))
            let sizes = [before, original.count].map { Int64($0).formatted(.byteCount(style: .file)) }
            note("converti de \(found.fileExtension.uppercased()) (\(sizes[0])) en \((target ?? found).fileExtension.uppercased()) (\(sizes[1]))")
        }
        let (bytes, format) = try TagWriter.tagged(original, values: TagValues(track: track, jpegArtwork: cover?.jpeg))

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
            if let old, old.standardizedFileURL != existing.standardizedFileURL, manager.fileExists(atPath: old.path) {
                if let url = try Self.trash(old) { trashed(url) }
            }
            if trashOriginal, !rebuild { Self.discard(source, permanently) }
            return existing.lastPathComponent
        }

        let partial = folder.appendingPathComponent(".crateprep-\(UUID().uuidString.prefix(8)).tmp")
        do {
            try Self.write(bytes, to: partial)
            guard try Self.readBack(partial) == Data(bytes) else { throw FilingError.copyMismatch }
            if let old, manager.fileExists(atPath: old.path) {
                if let url = try Self.trash(old) { trashed(url) }
            }
            let destination = Self.freeName(for: track, extension: format.fileExtension, in: folder)
            try manager.moveItem(at: partial, to: destination)
            Self.removeSidecars(of: [partial, destination])
            if trashOriginal, !rebuild, source.standardizedFileURL != destination.standardizedFileURL {
                Self.discard(source, permanently)
            }
            return destination.lastPathComponent
        } catch {
            try? manager.removeItem(at: partial)
            Self.removeSidecars(of: [partial])
            throw error
        }
    }

    /// Annule un remplacement : l'ancien fichier sort de la corbeille, le nouveau y va.
    public func restore(_ trashed: URL, as oldName: String, replacing newName: String, in folder: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: trashed.path) else { throw FilingError.trashEmptied }
        let old = folder.appendingPathComponent(oldName), new = folder.appendingPathComponent(newName)
        guard oldName == newName || !manager.fileExists(atPath: old.path) else { throw FilingError.nameTaken }
        let moved = manager.fileExists(atPath: new.path) ? try Self.trash(new) : nil
        do { try manager.moveItem(at: trashed, to: old) } catch {
            if let moved { try? manager.moveItem(at: moved, to: new) }
            throw error
        }
        Self.removeSidecars(of: [old, new])
    }

    private static func trash(_ url: URL) throws -> URL? {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }

    /// Si la corbeille refuse, l'original reste en place : rien n'est perdu.
    private static func discard(_ url: URL, _ permanently: Bool) {
        if permanently { try? FileManager.default.removeItem(at: url) } else { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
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
    static func removeSidecars(of urls: [URL]) {
        for url in urls {
            for name in ["com.apple.provenance", "com.apple.quarantine"] { removexattr(url.path, name, 0) }
            let sidecar = url.deletingLastPathComponent().appendingPathComponent("._\(url.lastPathComponent)")
            if FileManager.default.fileExists(atPath: sidecar.path) { try? FileManager.default.removeItem(at: sidecar) }
        }
    }
}
