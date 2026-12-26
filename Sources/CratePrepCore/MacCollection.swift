import Foundation

/// What is added to a track of the drive once it is in the playlist.
public struct KeyDetails: Sendable {
    struct Cover: Sendable {
        var small: [UInt8]
        var medium: [UInt8]

        /// The image contained in the file, in the two sizes that players read.
        init?(of url: URL) async {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let block = await FileInspector.picture(url, handle) else { return nil }
            // A few fields precede the image.
            let signatures: [[UInt8]] = [[0xFF, 0xD8, 0xFF], [0x89, 0x50, 0x4E, 0x47]]
            let starts = signatures.compactMap { block.range(of: Data($0))?.lowerBound }
            guard let start = starts.min(), let small = CoverImage.normalized(block[start...], side: 80), let medium = CoverImage.normalized(block[start...], side: 240) else { return nil }
            self.small = small
            self.medium = medium
        }
    }

    var cover: Cover?
    var analysis: MacAnalysis?
}

/// The analysis of a track by rekordbox on the Mac: BPM, key, beat grid and waveforms.
struct MacAnalysis: Sendable {
    var files: [URL]
    var tempo: Int
    var key: String?
    var date: String

    /// The analysis file repeats the path of the track: it must become that of the drive.
    static func relocated(_ bytes: [UInt8], to path: String) -> [UInt8]? {
        guard bytes.code(0) == "PMAI", bytes.count >= 28, bytes.be32(8) == bytes.count, case let head = bytes.be32(4), head >= 28, head + 16 <= bytes.count,
              bytes.code(head) == "PPTH", case let end = head + bytes.be32(head + 8), end > head, end <= bytes.count else { return nil }
        let text = path.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] as [UInt8] } + ([0, 0] as [UInt8])
        let section = [UInt8].code("PPTH") + [UInt8].be32(16) + [UInt8].be32(16 + text.count) + [UInt8].be32(text.count) + text
        var result = Array(bytes[..<head]) + section + bytes[end...]
        result.replaceSubrange(8..<12, with: [UInt8].be32(result.count))
        return result
    }
}

/// The analyses of the collection, to be matched with a file on the drive.
struct MacAnalyses: Sendable {
    fileprivate var byIdentity: [String: MacAnalysis] = [:]
    /// By location, with the date of the analysis.
    fileprivate var byPath: [String: (analysis: MacAnalysis, date: Date)] = [:]
    /// Every file of the collection, analysed or not.
    fileprivate var paths: Set<String> = []

    fileprivate static func normalized(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    /// rekordbox keeps the size from the day of the import: a file replaced then reanalysed is recognized by an analysis more recent than itself.
    subscript(file: RekordboxFile) -> MacAnalysis? {
        if let found = byIdentity[MacCollection.identity(file.url.lastPathComponent, file.size)] { return found }
        guard let found = byPath[Self.normalized(file.url.path)], found.date > file.modified else { return nil }
        return found.analysis
    }

    func contains(_ file: RekordboxFile) -> Bool { paths.contains(Self.normalized(file.url.path)) }
}

/// Files without a valid analysis.
public struct AnalysisNeeds: Sendable, Equatable {
    /// To import into rekordbox, which then analyses them by itself.
    public var new: Set<String> = []
    /// Already in the collection, but never analysed or replaced since: rekordbox does not pick them up again on import.
    public var known: Set<String> = []
    public var all: Set<String> { new.union(known) }
}

/// The rekordbox collection of the Mac, read from a copy: the original is never opened.
public enum MacCollection {
    /// The same encryption key for every installation of rekordbox 6 and 7.
    static let key = "402fd482c38817c35ffa8ffb8c7d93143b749e7d315df7a81732a1ff43608497"

    /// rekordbox lets its database be moved. `CRATEPREP_REKORDBOX` points to another one, for testing.
    public static var defaultURL: URL? {
        if let path = ProcessInfo.processInfo.environment["CRATEPREP_REKORDBOX"] { return URL(fileURLWithPath: path) }
        let options = URL.applicationSupportDirectory.appendingPathComponent("Pioneer/rekordboxAgent/storage/options.json")
        var path = URL.libraryDirectory.appendingPathComponent("Pioneer/rekordbox/master.db").path
        if let data = try? Data(contentsOf: options), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pairs = json["options"] as? [[Any]], let found = pairs.first(where: { $0.first as? String == "db-path" })?.last as? String {
            path = found
        }
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    public static func lastChange() -> [Date?] {
        guard let url = defaultURL else { return [] }
        return [url.path, url.path + "-wal"].map { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }
    }

    /// Same name and same size: it is the same file, wherever it was imported from.
    static func identity(_ name: String, _ size: Int) -> String { "\(size) \(name.precomposedStringWithCanonicalMapping.lowercased())" }

    static func analyses(in url: URL) throws -> MacAnalyses {
        let manager = FileManager.default, folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString), copy = folder.appendingPathComponent("master.db")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        try manager.copyItem(at: url, to: copy)
        if manager.fileExists(atPath: url.path + "-wal") { try manager.copyItem(atPath: url.path + "-wal", toPath: copy.path + "-wal") }
        let share = url.deletingLastPathComponent().appendingPathComponent("share")
        let database = try EncryptedDatabase(copy, key: key)
        let rows = try database.rows("""
            SELECT c.FolderPath, c.FileSize, c.BPM, c.AnalysisDataPath, k.ScaleName FROM djmdContent c LEFT JOIN djmdKey k ON k.ID = c.KeyID
            WHERE c.rb_local_deleted = 0 AND c.BPM > 0 AND c.AnalysisDataPath <> '' AND c.FileSize > 0
            """)
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        var result = MacAnalyses()
        result.paths = Set(try database.rows("SELECT FolderPath FROM djmdContent WHERE rb_local_deleted = 0").compactMap { $0["FolderPath"].map(MacAnalyses.normalized) })
        for row in rows {
            guard let path = row["FolderPath"], let size = row["FileSize"].flatMap({ Int($0) }), let tempo = row["BPM"].flatMap({ Int($0) }), let analysis = row["AnalysisDataPath"] else { continue }
            let main = share.appendingPathComponent(analysis)
            // Players read the first one; the other two hold the colour waveforms.
            let files = ["DAT", "EXT", "2EX"].map { main.deletingPathExtension().appendingPathExtension($0) }.filter { manager.fileExists(atPath: $0.path) }
            guard files.first?.pathExtension == "DAT" else { continue }
            let date = (try? manager.attributesOfItem(atPath: main.path)[.modificationDate] as? Date) ?? Date()
            let found = MacAnalysis(files: files, tempo: tempo, key: row["ScaleName"], date: day.string(from: date))
            result.byIdentity[identity((path as NSString).lastPathComponent, size)] = found
            result.byPath[MacAnalyses.normalized(path)] = (found, date)
        }
        return result
    }
}
