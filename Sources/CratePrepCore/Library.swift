import AVFoundation

public enum AudioScanner {
    private static let ignoredExtensions: Set<String> = ["app", "photoslibrary", "musiclibrary", "tvlibrary", "bundle"]

    /// Fichiers audio d'un dossier, sous-dossiers compris. Les téléchargements en cours et les fichiers cachés sont ignorés.
    public static func files(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var result: [URL] = []
        for case let url as URL in walker {
            let ext = url.pathExtension.lowercased()
            if ignoredExtensions.contains(ext) || ["download", "crdownload", "part"].contains(ext) {
                walker.skipDescendants()
                continue
            }
            guard AudioFormat.knownExtensions.contains(ext),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { continue }
            result.append(url.standardizedFileURL)
        }
        return result
    }

    /// Efface d'un dossier de l'app les fichiers que personne n'attend plus, puis les sous-dossiers vides.
    /// Renvoie le nombre de fichiers effacés et la place libérée.
    @discardableResult
    public static func sweep(_ folder: URL, olderThan age: TimeInterval, keeping kept: Set<String> = []) -> (count: Int, bytes: Int64) {
        let manager = FileManager.default, root = folder.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey]
        guard let walker = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return (0, 0) }
        var folders: [URL] = [], count = 0, bytes: Int64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            if values.isDirectory == true { folders.append(url); continue }
            let date = max(values.contentModificationDate ?? .distantPast, values.addedToDirectoryDate ?? .distantPast)
            guard -date.timeIntervalSinceNow >= age, !kept.contains(url.standardizedFileURL.path), !kept.contains(url.path) else { continue }
            guard (try? manager.removeItem(at: url)) != nil, url.lastPathComponent != ".DS_Store" else { continue }
            count += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        // Les plus profonds d'abord ; `rmdir` refuse un dossier qui contient encore quelque chose.
        for url in folders.sorted(by: { $0.path.count > $1.path.count }) {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if age == 0 || -date.timeIntervalSinceNow >= 1 { rmdir(url.path) }
        }
        return (count, bytes)
    }

    public static func read(_ url: URL, origin: FileOrigin) async -> AudioCandidate {
        var candidate = AudioCandidate(path: url.path, origin: origin)
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.isNumeric { candidate.duration = duration.seconds }
        if url.pathExtension.lowercased() == "flac" {
            (candidate.title, candidate.artist) = flacTags(url)
        } else if let metadata = try? await asset.load(.commonMetadata) {
            for item in metadata {
                guard let value = try? await item.load(.stringValue), !value.isEmpty else { continue }
                if item.commonKey == .commonKeyTitle { candidate.title = candidate.title ?? value }
                if item.commonKey == .commonKeyArtist { candidate.artist = candidate.artist ?? value }
            }
        }
        return candidate
    }

    /// Parcourt les blocs d'en-tête sans charger le son.
    private static func flacTags(_ url: URL) -> (String?, String?) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (nil, nil) }
        defer { try? handle.close() }
        func read(_ count: Int) -> [UInt8] { (try? handle.read(upToCount: count)).flatMap { $0 }.map(Array.init) ?? [] }
        let start = read(10)
        guard start.count == 10 else { return (nil, nil) }
        try? handle.seek(toOffset: UInt64(ID3.leadingTagLength(start)))
        guard read(4).code(0) == "fLaC" else { return (nil, nil) }
        while true {
            let header = read(4)
            guard header.count == 4 else { return (nil, nil) }
            let size = header.be24(1)
            if header[0] & 0x7F == 4 {
                var title: String?, artist: String?
                for comment in TagWriter.parseComments(read(size))?.comments ?? [] {
                    let text = String(decoding: comment, as: UTF8.self)
                    guard let separator = text.firstIndex(of: "=") else { continue }
                    let value = String(text[text.index(after: separator)...])
                    switch text[..<separator].uppercased() {
                    case "TITLE": title = title ?? value
                    case "ARTIST": artist = artist.map { "\($0), \(value)" } ?? value
                    default: break
                    }
                }
                return (title, artist)
            }
            if header[0] & 0x80 != 0 { return (nil, nil) }
            guard let offset = try? handle.offset() else { return (nil, nil) }
            try? handle.seek(toOffset: offset + UInt64(size))
        }
    }

    /// Décode la fin du fichier : un téléchargement tronqué échoue ici.
    static func verifyPlayable(_ url: URL) throws {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { throw TagError.incomplete }
        let frames = AVAudioFrameCount(min(file.length, 8192))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return }
        file.framePosition = file.length - AVAudioFramePosition(frames)
        do { try file.read(into: buffer, frameCount: frames) } catch { throw TagError.incomplete }
        guard buffer.frameLength > 0 else { throw TagError.incomplete }
    }
}

/// Cache des lectures : seuls les fichiers nouveaux ou modifiés sont relus.
public actor AudioIndex {
    private struct Stamp: Equatable { var size: Int; var modified: Date }
    private var cache: [String: (stamp: Stamp, candidate: AudioCandidate)] = [:]

    public init() {}

    /// `settled` ne retient que les fichiers inchangés depuis quelques secondes ; le second résultat dit s'il en reste à attendre.
    public func candidates(in folders: [URL], origin: FileOrigin, excluding: [String] = [],
                           settled: TimeInterval = 0) async -> (ready: [AudioCandidate], pending: Bool) {
        var stamped: [(URL, Stamp)] = []
        var pending = false
        var seen: Set<String> = []
        for folder in folders {
            for url in AudioScanner.files(in: folder) where seen.insert(url.path).inserted {
                if excluding.contains(where: { url.path.hasPrefix($0 + "/") }) { continue }
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date else { continue }
                if settled > 0, abs(modified.timeIntervalSinceNow) < settled { pending = true; continue }
                stamped.append((url, Stamp(size: size, modified: modified)))
            }
        }
        var result: [AudioCandidate] = []
        var toRead: [(URL, Stamp)] = []
        for (url, stamp) in stamped {
            if let hit = cache[url.path], hit.stamp == stamp {
                var candidate = hit.candidate
                candidate.origin = origin
                result.append(candidate)
            } else {
                toRead.append((url, stamp))
            }
        }
        await withTaskGroup(of: (Stamp, AudioCandidate).self) { group in
            var iterator = toRead.makeIterator()
            for _ in 0..<8 {
                guard let (url, stamp) = iterator.next() else { break }
                group.addTask { (stamp, await AudioScanner.read(url, origin: origin)) }
            }
            for await (stamp, candidate) in group {
                cache[candidate.path] = (stamp, candidate)
                result.append(candidate)
                if let (url, stamp) = iterator.next() {
                    group.addTask { (stamp, await AudioScanner.read(url, origin: origin)) }
                }
            }
        }
        return (result, pending)
    }
}
