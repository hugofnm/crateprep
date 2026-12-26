import Foundation

/// Lien entre le dossier d'une playlist et une playlist rekordbox de la même clé.
public struct RekordboxLink: Codable, Hashable, Sendable {
    /// Dossiers rekordbox qui contiennent la playlist, puis son nom.
    public var playlist: [String]
    /// Clé de la dernière synchronisation.
    public var volume: String?
    /// Fichiers déjà synchronisés, depuis la racine de la clé. Un morceau retiré à la main de la playlist n'y est donc pas remis.
    public var synced: Set<String> = []
    public var lastSync: Date?

    public init(playlist: [String]) { self.playlist = playlist }

    public var name: String { playlist.joined(separator: " › ") }
}

/// Un fichier audio du dossier lié.
public struct RekordboxFile: Hashable, Sendable {
    public var url: URL
    /// Chemin depuis la racine de la clé, tel que rekordbox l'enregistre.
    public var path: String
    public var size: Int
    public var modified: Date
    /// Informations connues de l'app, plus complètes que celles lues dans le fichier.
    public var track: Track?
}

public struct RekordboxResult: Equatable, Sendable {
    public var added = 0
    public var removed = 0
    /// Disparitions trop nombreuses pour être retirées sans accord.
    public var withheld = 0
    public var synced: Set<String> = []
    /// Morceaux complétés par une jaquette ou une analyse.
    public var completed = 0
}

public enum RekordboxSync {
    /// Ce qu'il faut changer dans une bibliothèque pour que la playlist suive le dossier.
    private struct Plan {
        var additions: [(file: RekordboxFile, id: Int?)] = []
        /// Fichiers remplacés sous le même nom. Un morceau exporté par rekordbox garde sa fiche et son analyse.
        var updates: [(file: RekordboxFile, id: Int)] = []
        var removals: Set<Int> = []
        var removedPaths: Set<String> = []
        var synced: Set<String> = []
        /// Morceaux de la playlist venant du dossier lié.
        var linkedCount = 0

        var isEmpty: Bool { additions.isEmpty && updates.isEmpty && removals.isEmpty }
        /// Trop de disparitions d'un coup : plutôt un accident qu'un tri.
        var isSuspicious: Bool { removals.count > 5 && removals.count * 2 > linkedCount }
    }

    // MARK: - Emplacements

    private static func folder(on volume: URL) -> URL { volume.appendingPathComponent("PIONEER/rekordbox") }
    private static func deviceURL(on volume: URL) -> URL { folder(on: volume).appendingPathComponent("export.pdb") }
    private static func oneURL(on volume: URL) -> URL { folder(on: volume).appendingPathComponent("exportLibrary.db") }
    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public static func isExported(on volume: URL) -> Bool { exists(deviceURL(on: volume)) || exists(oneURL(on: volume)) }

    /// Dates des deux bibliothèques : elles changent quand rekordbox ou une platine y écrit.
    public static func lastChange(on volume: URL) -> [Date?] {
        [deviceURL(on: volume), oneURL(on: volume), URL(fileURLWithPath: oneURL(on: volume).path + "-wal")].map {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
    }

    private static func openDevice(on volume: URL) throws -> DeviceLibrary? {
        let url = deviceURL(on: volume)
        guard exists(url) else { return nil }
        do { return try DeviceLibrary([UInt8](Data(contentsOf: url))) } catch let error as RekordboxError { throw error } catch {
            throw RekordboxError.unreadable(error.localizedDescription)
        }
    }

    private static func openOne(on volume: URL) throws -> OneLibrary? {
        let url = oneURL(on: volume)
        return exists(url) ? try OneLibrary(url) : nil
    }

    /// Les playlists de la clé que l'on peut lier.
    public static func playlists(on volume: URL) throws -> [[String]] {
        guard let library = try openDevice(on: volume) as KeyLibrary? ?? openOne(on: volume) else { throw RekordboxError.notExported }
        return try library.playlists().map(\.path)
    }

    // MARK: - Fichiers

    /// rekordbox enregistre les accents sous leur forme composée.
    static func path(of url: URL, on volume: URL) -> String? {
        let root = volume.standardizedFileURL.path, path = url.standardizedFileURL.path
        guard path.hasPrefix(root + "/") else { return nil }
        return String(path.dropFirst(root.count)).precomposedStringWithCanonicalMapping
    }

    /// Les fichiers du dossier, ceux de `order` d'abord. `nil` si le dossier est illisible : une clé muette n'est pas une clé vide.
    public static func files(in folder: URL, on volume: URL, order: [(name: String, track: Track)] = []) -> [RekordboxFile]? {
        guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil else { return nil }
        var ranks: [String: (rank: Int, track: Track)] = [:]
        for (rank, item) in order.enumerated() {
            guard let path = path(of: folder.appendingPathComponent(item.name), on: volume), ranks[path] == nil else { continue }
            ranks[path] = (rank, item.track)
        }
        let found = AudioScanner.files(in: folder.standardizedFileURL).compactMap { url -> RekordboxFile? in
            guard let path = path(of: url, on: volume), let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize else { return nil }
            return RekordboxFile(url: url, path: path, size: size, modified: values.contentModificationDate ?? .distantPast, track: ranks[path]?.track)
        }
        return found.sorted { (ranks[$0.path]?.rank ?? .max, $0.path) < (ranks[$1.path]?.rank ?? .max, $1.path) }
    }

    /// Écarte les nouveaux fichiers illisibles ou en cours de copie, et lit le titre et l'artiste de ceux que l'app ne connaît pas.
    public static func prepare(_ files: [RekordboxFile], for link: RekordboxLink, settling delay: TimeInterval = 10) async
        -> (ready: [RekordboxFile], unreadable: [String], isSettling: Bool) {
        var ready: [RekordboxFile] = [], unreadable: [String] = [], isSettling = false
        for var file in files {
            if !link.synced.contains(file.path) {
                if abs(file.modified.timeIntervalSinceNow) < delay {
                    isSettling = true
                    continue
                }
                guard Sound(file.url) != nil else {
                    unreadable.append(file.path)
                    continue
                }
                if file.track == nil {
                    let tags = await AudioScanner.read(file.url, origin: .library)
                    if let title = tags.title { file.track = Track(songID: "", title: title, artist: tags.artist ?? "") }
                }
            }
            ready.append(file)
        }
        return (ready, unreadable, isSettling)
    }

    // MARK: - Plan

    private static func playlist(_ link: RekordboxLink, in library: KeyLibrary) throws -> Int {
        guard let id = try library.playlists().first(where: { $0.path == link.playlist })?.id else { throw RekordboxError.playlistGone }
        return id
    }

    private static func plan(_ library: KeyLibrary, link: RekordboxLink, folder: URL, on volume: URL, files: [RekordboxFile]) throws -> Plan {
        let entries = try library.entries(of: playlist(link, in: library)), listed = Set(entries), tracks = try library.tracks()
        let known = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // FAT32 et exFAT ne distinguent pas les majuscules.
        let ids = Dictionary(tracks.map { ($0.path.lowercased(), $0.id) }, uniquingKeysWith: { first, second in listed.contains(first) ? first : second })
        // Une playlist entièrement vide a été refaite, pas triée morceau par morceau.
        let synced = entries.isEmpty ? [] : link.synced
        var plan = Plan(), present: Set<Int> = []
        for file in files {
            let id = ids[file.path.lowercased()]
            plan.synced.insert(file.path)
            if let id, let track = known[id] {
                present.insert(id)
                if track.size != file.size, track.isOurs { plan.updates.append((file, id)) }
            }
            // Dans la playlist, ou retiré de celle-ci dans rekordbox.
            if id.map(listed.contains) == true || synced.contains(file.path) { continue }
            plan.additions.append((file, id))
        }
        let root = (path(of: folder, on: volume) ?? "") + "/"
        for id in listed {
            guard let path = known[id]?.path else { continue }
            let isInside = path.lowercased().hasPrefix(root.lowercased())
            guard isInside || synced.contains(path) else { continue }
            plan.linkedCount += 1
            // Un fichier présent mais écarté à la lecture (vide, en cours de copie) n'a pas disparu.
            if present.contains(id) || (isInside && exists(volume.appendingPathComponent(path))) { continue }
            plan.removals.insert(id)
            plan.removedPaths.insert(path)
        }
        return plan
    }

    /// Lecture seule, donc possible quand rekordbox est ouvert. `false` au moindre doute.
    public static func isUpToDate(_ link: RekordboxLink, folder: URL, on volume: URL, id volumeID: String, files: [RekordboxFile]) -> Bool {
        guard link.volume == volumeID, let library = try? openDevice(on: volume) else { return false }
        return (try? plan(library, link: link, folder: folder, on: volume, files: files))?.isEmpty == true
    }

    /// Fichiers du dossier déjà synchronisés que rekordbox a sortis de la playlist : ils n'y reviennent pas sans accord. Lecture seule.
    public static func withdrawn(_ link: RekordboxLink, on volume: URL, id volumeID: String, files: [RekordboxFile]) -> Set<String> {
        guard link.volume == volumeID, let library = try? openDevice(on: volume) as KeyLibrary? ?? openOne(on: volume),
              let entries = try? library.entries(of: playlist(link, in: library)), !entries.isEmpty, let tracks = try? library.tracks() else { return [] }
        let listed = Set(entries), paths = Set(tracks.filter { listed.contains($0.id) }.map { $0.path.lowercased() })
        return Set(files.map(\.path).filter { link.synced.contains($0) && !paths.contains($0.lowercased()) })
    }

    // MARK: - Jaquettes et analyses

    /// Morceaux de la playlist ajoutés par l'app qui attendent encore une jaquette ou une analyse.
    private static func incomplete(_ library: KeyLibrary, link: RekordboxLink) throws -> [KeyTrack] {
        let listed = Set(try library.entries(of: playlist(link, in: library)))
        return try library.tracks().filter { listed.contains($0.id) && $0.isOurs && (!$0.isAnalysed || !$0.hasArtwork) }
    }

    private static func completions(_ library: KeyLibrary, link: RekordboxLink, details: [String: KeyDetails]) throws -> [(KeyTrack, KeyDetails)] {
        try incomplete(library, link: link).compactMap { track in
            guard let detail = details[track.path], (detail.cover != nil && !track.hasArtwork) || (detail.analysis != nil && !track.isAnalysed) else { return nil }
            return (track, detail)
        }
    }

    /// Nombre de morceaux ajoutés par l'app qui n'ont pas encore été analysés.
    public static func unanalysed(_ link: RekordboxLink, on volume: URL) -> Int {
        guard let library = try? openDevice(on: volume) as KeyLibrary? ?? openOne(on: volume) else { return 0 }
        return (try? incomplete(library, link: link).filter { !$0.isAnalysed }.count) ?? 0
    }

    /// Fichiers que ni la clé ni la collection du Mac n'ont encore analysés. Lecture seule, donc possible quand rekordbox est ouvert.
    public static func waitingForAnalysis(_ files: [RekordboxFile], on volume: URL, collection: URL? = MacCollection.defaultURL) throws -> AnalysisNeeds {
        guard let library = try openDevice(on: volume) as KeyLibrary? ?? openOne(on: volume) else { throw RekordboxError.notExported }
        let done = Set(try library.tracks().filter(\.isAnalysed).map { "\($0.size) \($0.path.lowercased())" })
        let left = files.filter { !done.contains("\($0.size) \($0.path.lowercased())") }
        guard !left.isEmpty, let collection else { return AnalysisNeeds() }
        let analyses = try MacCollection.analyses(in: collection)
        var needs = AnalysisNeeds()
        for file in left where analyses[file] == nil {
            let name = MacCollection.identity(file.url.lastPathComponent, file.size)
            if analyses.contains(file) { needs.known.insert(name) } else { needs.new.insert(name) }
        }
        return needs
    }

    /// Prépare ce qui manque aux morceaux ajoutés par l'app : la jaquette du fichier, et l'analyse de la collection du Mac si elle existe.
    public static func details(for files: [RekordboxFile], link: RekordboxLink, on volume: URL, collection: URL? = MacCollection.defaultURL) async -> [String: KeyDetails] {
        guard let library = try? openDevice(on: volume) as KeyLibrary? ?? openOne(on: volume), let tracks = try? library.tracks() else { return [:] }
        let known = Dictionary(tracks.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let analyses = collection.flatMap { try? MacCollection.analyses(in: $0) }
        var result: [String: KeyDetails] = [:]
        for file in files {
            let track = known[file.path.lowercased()]
            guard track?.isOurs != false else { continue }
            var detail = KeyDetails()
            if track?.hasArtwork != true { detail.cover = await KeyDetails.Cover(of: file.url) }
            if track?.isAnalysed != true || track?.size != file.size { detail.analysis = analyses?[file] }
            if detail.cover != nil || detail.analysis != nil { result[track?.path ?? file.path] = detail }
        }
        return result
    }

    private static func store(_ data: Data, at path: String, on volume: URL) throws {
        let url = volume.appendingPathComponent(path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch { throw RekordboxError.unreadable(error.localizedDescription) }
    }

    /// Deux tailles par image, vingt images par dossier, comme rekordbox.
    private static func write(_ cover: KeyDetails.Cover, id: Int, on volume: URL) throws -> String {
        let base = String(format: "/PIONEER/Artwork/%05d/a%d", (id - 1) / 20 + 1, id)
        try store(Data(cover.small), at: base + ".jpg", on: volume)
        try store(Data(cover.medium), at: base + "_m.jpg", on: volume)
        return base + ".jpg"
    }

    private static func write(_ analysis: MacAnalysis, for path: String, on volume: URL) throws -> KeyAnalysis {
        // Le dossier dépend du chemin du morceau, sans jamais reprendre celui d'un autre.
        var hash = path.lowercased().utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }, folder = ""
        repeat {
            folder = String(format: "/PIONEER/USBANLZ/P%03X/%08X", hash >> 20, hash)
            hash &+= 1
        } while exists(volume.appendingPathComponent(folder))
        for file in analysis.files {
            guard let data = (try? Data(contentsOf: file)).flatMap({ MacAnalysis.relocated([UInt8]($0), to: path) }) else { throw RekordboxError.unreadable("analyse incomplète") }
            try store(Data(data), at: "\(folder)/ANLZ0000.\(file.pathExtension.uppercased())", on: volume)
        }
        return KeyAnalysis(path: "\(folder)/ANLZ0000.DAT", tempo: analysis.tempo, key: analysis.key, date: analysis.date)
    }

    // MARK: - Écriture

    /// Écrit les changements dans les deux bibliothèques de la clé, après en avoir fait une copie. `isRunning` dit si rekordbox est ouvert.
    public static func apply(_ link: RekordboxLink, folder: URL, on volume: URL, id volumeID: String, files: [RekordboxFile], details: [String: KeyDetails] = [:], backups: URL,
                             allowsManyRemovals: Bool = false, isRunning: () -> Bool = { false }) throws -> RekordboxResult {
        guard !isRunning() else { throw RekordboxError.isRunning }
        var link = link
        // Une autre clé, ou la même après formatage : ce qui a été fait sur l'ancienne ne compte pas.
        if link.volume != volumeID { link.synced = [] }
        let one = try openOne(on: volume)
        try one?.begin()
        var isDone = false
        defer { if !isDone { one?.rollback() } }
        // Lue après la réservation de l'autre, pour que les deux soient du même instant.
        let device = try openDevice(on: volume)
        let libraries = [one as KeyLibrary?, device].compactMap { $0 }
        guard !libraries.isEmpty else { throw RekordboxError.notExported }

        var plans = try libraries.map { try plan($0, link: link, folder: folder, on: volume, files: files) }
        var result = RekordboxResult()
        result.synced = plans.reduce(into: []) { $0.formUnion($1.synced) }
        if !allowsManyRemovals, plans.contains(where: \.isSuspicious) {
            result.withheld = plans.map(\.removals.count).max() ?? 0
            for index in plans.indices {
                // Gardés dans le lien, pour être encore proposés au retrait.
                result.synced.formUnion(plans[index].removedPaths)
                plans[index].removals = []
            }
        }
        let missing = try libraries.map { try completions($0, link: link, details: details) }
        guard plans.contains(where: { !$0.isEmpty }) || missing.contains(where: { !$0.isEmpty }) else { return result }
        try backUp(volume, to: backups, keeping: 10)

        // Un nouveau morceau reçoit le même identifiant dans les deux bibliothèques.
        let known = try libraries.map { try $0.tracks() }
        var next = (known.joined().map(\.id).max() ?? 0) + 1, created: [String: KeyNewTrack] = [:], unreadable: Set<String> = []
        var nextArtwork = (try libraries.map { try $0.lastArtwork() }.max() ?? 0) + 1, stored: [String: (artwork: (id: Int, path: String)?, analysis: KeyAnalysis?)] = [:]
        let masterIDs = Dictionary(uniqueKeysWithValues: files.map { ($0.path, Int.random(in: 1..<1 << 28)) })
        for (index, library) in libraries.enumerated() {
            let plan = plans[index], playlist = try playlist(link, in: library)
            var appended: [Int] = []
            for (file, id) in plan.additions {
                if let id {
                    appended.append(id)
                    continue
                }
                if created[file.path] == nil {
                    guard let track = newTrack(file, id: next, masterID: masterIDs[file.path] ?? 0) else {
                        // Devenu illisible entre-temps : il attendra la prochaine fois.
                        unreadable.insert(file.path)
                        continue
                    }
                    created[file.path] = track
                    next += 1
                }
                guard let track = created[file.path] else { continue }
                try library.add(track)
                appended.append(track.id)
            }
            for (file, id) in plan.updates {
                if let sound = Sound(file.url) { try library.update(track: id, size: file.size, sound: sound) }
                // L'ancienne analyse ne correspond plus au son.
                if known[index].contains(where: { $0.id == id && $0.isAnalysed }) { try library.setAnalysis(.none, of: id) }
            }
            let expected = try library.entries(of: playlist).filter { !plan.removals.contains($0) } + appended
            try library.edit(playlist, removing: plan.removals, appending: appended)
            for (track, detail) in try completions(library, link: link, details: details) {
                if stored[track.path] == nil {
                    stored[track.path] = (nil, nil)
                    if let cover = detail.cover {
                        stored[track.path]?.artwork = (nextArtwork, try write(cover, id: nextArtwork, on: volume))
                        nextArtwork += 1
                    }
                    if let analysis = detail.analysis { stored[track.path]?.analysis = try write(analysis, for: track.path, on: volume) }
                }
                if !track.hasArtwork, let artwork = stored[track.path]?.artwork { try library.setArtwork(artwork.id, path: artwork.path, of: track.id) }
                if !track.isAnalysed, let analysis = stored[track.path]?.analysis { try library.setAnalysis(analysis, of: track.id) }
            }
            result.completed = max(result.completed, missing[index].count)
            // Le fichier n'existe plus : le morceau quitte aussi la clé, sauf si rekordbox l'a analysé ou s'il sert ailleurs.
            for track in known[index] where plan.removals.contains(track.id) && (track.isOurs || !track.isAnalysed) && !exists(volume.appendingPathComponent(track.path)) {
                if try !library.isUsed(track.id) { try library.delete(track: track.id) }
            }
            guard try library.entries(of: playlist) == expected else { throw RekordboxError.damaged }
            result.added = max(result.added, appended.count)
            result.removed = max(result.removed, plan.removals.count)
        }
        result.synced.subtract(unreadable)

        let output = device.flatMap { $0.isChanged ? $0.finished() : nil }
        // Relu comme le ferait une platine, avant de remplacer quoi que ce soit.
        if let output, let device {
            let check = try DeviceLibrary(output), id = try playlist(link, in: check)
            guard try check.entries(of: id) == device.entries(of: id), Set(try check.entries(of: id)).isSubset(of: try check.tracks().map(\.id)) else { throw RekordboxError.damaged }
        }
        guard !isRunning() else { throw RekordboxError.isRunning }
        // Si la seconde écriture échoue, la synchronisation suivante complète ce qui manque.
        try one?.commit()
        isDone = true
        if let output { try replace(deviceURL(on: volume), with: output) }
        return result
    }

    private static func newTrack(_ file: RekordboxFile, id: Int, masterID: Int) -> KeyNewTrack? {
        guard let sound = Sound(file.url) else { return nil }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let today = day.string(from: Date()), created = (try? file.url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        func clean(_ text: String?) -> String? {
            text.map { String($0.precomposedStringWithCanonicalMapping.prefix(255)) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let track = file.track
        return KeyNewTrack(id: id, masterID: masterID, path: file.path, size: file.size, sound: sound,
                           title: clean(track?.title) ?? file.url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping,
                           artist: clean(track?.artist), albumArtist: clean(track?.albumArtist), composer: clean(track?.composer),
                           album: clean(track?.album), genre: clean(track?.genre), isrc: track?.isrc ?? "",
                           trackNumber: track?.trackNumber ?? 0, discNumber: track?.discNumber ?? 0,
                           year: track?.releaseDate.flatMap { Int($0.prefix(4)) } ?? 0,
                           dateCreated: created.map(day.string) ?? today, dateAdded: today)
    }

    /// Écrit à côté puis échange les fichiers : une coupure laisse l'ancien ou le nouveau, jamais la moitié.
    private static func replace(_ url: URL, with bytes: [UInt8]) throws {
        let temporary = url.appendingPathExtension("tmp")
        do {
            try Data(bytes).write(to: temporary)
            let handle = try FileHandle(forUpdating: temporary)
            _ = fcntl(handle.fileDescriptor, F_FULLFSYNC)
            try handle.close()
            guard try Data(contentsOf: temporary) == Data(bytes), rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw RekordboxError.unreadable(error.localizedDescription)
        }
    }

    private static func backUp(_ volume: URL, to folder: URL, keeping count: Int) throws {
        let manager = FileManager.default, formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let copy = folder.appendingPathComponent("copie-\(formatter.string(from: Date()))")
        do {
            try manager.createDirectory(at: copy, withIntermediateDirectories: true)
            for url in [deviceURL(on: volume), oneURL(on: volume)] where exists(url) {
                let target = copy.appendingPathComponent(url.lastPathComponent)
                try manager.copyItem(at: url, to: target)
                guard manager.contentsEqual(atPath: url.path, andPath: target.path) else { throw RekordboxError.backupFailed }
            }
        } catch {
            try? manager.removeItem(at: copy)
            throw RekordboxError.backupFailed
        }
        let old = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("copie-") }.sorted().dropLast(count)
        for name in old { try? manager.removeItem(at: folder.appendingPathComponent(name)) }
    }
}
