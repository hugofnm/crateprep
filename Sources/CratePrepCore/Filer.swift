import Foundation

public enum FilingError: LocalizedError {
    case sourceMissing, notEnoughSpace, copyMismatch, artworkUnavailable, conversionFailed, trashEmptied, nameTaken

    public var errorDescription: String? {
        switch self {
        case .sourceMissing: L("The original file has disappeared.")
        case .notEnoughSpace: L("Not enough space left in the destination folder.")
        case .artworkUnavailable: L("The cover could not be downloaded. Check your connection, then try again.")
        case .conversionFailed: L("The file could not be converted.")
        case .trashEmptied: L("The old file is no longer in the Trash.")
        case .nameTaken: L("Another file has taken the name of the old one.")
        case .copyMismatch: L("The copy does not match the original. Check the drive.")
        }
    }
}

/// Adds the metadata then files the tracks, one by one.
public actor Filer {
    private let artwork: ArtworkFinder?

    /// `findsCovers` set to `false` avoids any network access.
    public init(session: URLSession = .shared, findsCovers: Bool = true) {
        artwork = findsCovers ? ArtworkFinder(session: session) : nil
    }

    /// Files a track and returns its final name. The original is moved to the Trash only after the copy has been read back.
    /// - `rules`: wanted format and quality. By default, nothing is converted.
    /// - `permanently`: deletes the original instead of moving it to the Trash.
    /// - `replacing`: filed file that this one replaces; it goes to the Trash. It can be `source` itself, to rebuild it.
    /// - `note`: receives what deserves to be written to the log.
    public func file(_ source: URL, track: Track, into folder: URL, trashOriginal: Bool, permanently: Bool = false, rules: ConversionRules = ConversionRules(),
                     replacing old: URL? = nil, note: @Sendable (String) -> Void = { _ in },
                     trashed: @Sendable (URL) -> Void = { _ in }) async throws -> String {
        let manager = FileManager.default
        guard manager.fileExists(atPath: source.path) else { throw FilingError.sourceMissing }
        let rebuild = old?.standardizedFileURL == source.standardizedFileURL
        // Already in the right place: nothing to copy.
        let root = folder.resolvingSymlinksInPath().path + "/", sourcePath = source.resolvingSymlinksInPath().path
        if !rebuild, sourcePath.hasPrefix(root) { return String(sourcePath.dropFirst(root.count)) }
        var original = [UInt8](try Data(contentsOf: source))
        // The check comes first: a truncated file must not replace a good download.
        guard let found = AudioFormat.detect(original) else { throw TagError.unsupported }
        let cover = try await artwork?.cover(for: track)
        if let cover { note(L("cover found via \(cover.source)")) } else { note(L("no cover found")) }
        // The extension can lie, and the conversion relies on it.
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
            note(L("converted from \(found.fileExtension.uppercased()) (\(sizes[0])) to \((target ?? found).fileExtension.uppercased()) (\(sizes[1]))"))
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

    /// Undoes a replacement: the old file comes out of the Trash, the new one goes in.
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

    /// If the Trash refuses, the original stays in place: nothing is lost.
    private static func discard(_ url: URL, _ permanently: Bool) {
        if permanently { try? FileManager.default.removeItem(at: url) } else { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
    }

    private static func write(_ bytes: [UInt8], to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(bytes))
        // Forces the write to the drive, not only to its cache.
        if fcntl(handle.fileDescriptor, F_FULLFSYNC) == -1 { try handle.synchronize() }
    }

    private static func readBack(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        return try handle.readToEnd() ?? Data()
    }

    /// Never replaces an existing file.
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

    /// On FAT32, macOS stores extended attributes in "._" files that players display as tracks.
    static func removeSidecars(of urls: [URL]) {
        for url in urls {
            for name in ["com.apple.provenance", "com.apple.quarantine"] { removexattr(url.path, name, 0) }
            let sidecar = url.deletingLastPathComponent().appendingPathComponent("._\(url.lastPathComponent)")
            if FileManager.default.fileExists(atPath: sidecar.path) { try? FileManager.default.removeItem(at: sidecar) }
        }
    }
}
