import Foundation

/// `exportLibrary.db`, la bibliothèque de la clé que lisent les platines récentes.
final class OneLibrary: KeyLibrary {
    typealias Value = EncryptedDatabase.Value
    typealias Row = EncryptedDatabase.Row

    /// La même clé de chiffrement pour toutes les clés USB.
    static let key = "r8gddnr4k847830ar6cqzbkk0el6qytmb3trbbx805jm74vez64i5o8fnrqryqls"
    /// Colonnes qui désignent un morceau : s'il y figure, il sert encore.
    private static let uses = [("playlist_content", "content_id"), ("history_content", "content_id"), ("myTag_content", "content_id"), ("cue", "content_id"),
                               ("recommendedLike", "content_id_1"), ("recommendedLike", "content_id_2")]
    private let database: EncryptedDatabase
    let url: URL

    init(_ url: URL) throws {
        self.url = url
        database = try EncryptedDatabase(url, key: Self.key)
        // Une clé USB peut être retirée juste après : l'écriture attend le support.
        try run("PRAGMA fullfsync = 1")
        guard try rows("SELECT dbVersion FROM property").first?["dbVersion"] == "1000" else { throw RekordboxError.unknownVersion }
    }

    // MARK: - SQL

    func rows(_ sql: String, _ values: [Value] = []) throws -> [Row] { try database.rows(sql, values) }

    func run(_ sql: String, _ values: [Value] = []) throws { _ = try rows(sql, values) }

    private func insert(_ table: String, _ columns: [(String, Value)]) throws {
        try run("INSERT INTO \(table) (\(columns.map(\.0).joined(separator: ","))) VALUES (\(columns.map { _ in "?" }.joined(separator: ",")))", columns.map(\.1))
    }

    private func isHealthy() -> Bool { (try? rows("PRAGMA quick_check"))?.first?["quick_check"] == "ok" }

    /// Réserve l'écriture : jusqu'à `commit`, personne d'autre ne peut modifier la base, qui tient alors dans un seul fichier.
    func begin() throws {
        guard try rows("PRAGMA wal_checkpoint(TRUNCATE)").first?["busy"] == "0" else { throw RekordboxError.busy }
        try run("BEGIN IMMEDIATE")
        let journal = (try? FileManager.default.attributesOfItem(atPath: url.path + "-wal"))?[.size] as? Int ?? 0
        guard journal == 0 else {
            rollback()
            throw RekordboxError.busy
        }
        guard isHealthy() else {
            rollback()
            throw RekordboxError.damaged
        }
    }

    func rollback() { try? run("ROLLBACK") }

    func commit() throws {
        guard isHealthy() else { throw RekordboxError.damaged }
        try run("COMMIT")
        _ = try? rows("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    // MARK: - Lecture

    func nodes() throws -> [KeyNode] {
        try rows("SELECT playlist_id, name, playlist_id_parent, attribute FROM playlist ORDER BY sequenceNo").map {
            KeyNode(id: Self.int($0["playlist_id"]), parent: Self.int($0["playlist_id_parent"]), name: $0["name"] ?? "",
                    kind: $0["attribute"] == "0" ? .playlist : $0["attribute"] == "1" ? .folder : .other)
        }
    }

    func tracks() throws -> [KeyTrack] {
        try rows("SELECT content_id, path, analysisDataFilePath, fileSize, image_id, masterDbId FROM content").map {
            KeyTrack(id: Self.int($0["content_id"]), path: $0["path"] ?? "", isAnalysed: $0["analysisDataFilePath"]?.isEmpty == false, hasArtwork: Self.int($0["image_id"]) > 0,
                     isOurs: Self.int($0["masterDbId"]) == KeyNewTrack.masterDatabase, size: Self.int($0["fileSize"]))
        }
    }

    func entries(of playlist: Int) throws -> [Int] {
        try rows("SELECT content_id FROM playlist_content WHERE playlist_id = ? ORDER BY sequenceNo, rowid", [.int(playlist)]).map { Self.int($0["content_id"]) }
    }

    private static func int(_ text: String?) -> Int { text.flatMap { Int($0) } ?? 0 }

    // MARK: - Écriture

    private func named(_ table: String, _ name: String?, _ extra: [(String, Value)] = []) throws -> Value {
        guard let name, !name.isEmpty else { return .null }
        let filter = extra.map { " AND \($0.0) IS ?" }.joined()
        if let id = try rows("SELECT \(table)_id AS id FROM \(table) WHERE name = ?\(filter)", [.text(name)] + extra.map(\.1)).first?["id"] { return .int(Self.int(id)) }
        let id = Self.int(try rows("SELECT MAX(\(table)_id) AS id FROM \(table)").first?["id"]) + 1
        try insert(table, [("\(table)_id", .int(id)), ("name", .text(name))] + extra)
        return .int(id)
    }

    func add(_ track: KeyNewTrack) throws {
        let artist = try named("artist", track.artist), albumArtist = try named("artist", track.albumArtist)
        let album = try named("album", track.album, [("artist_id", albumArtist)])
        let genre = try named("genre", track.genre), composer = try named("artist", track.composer)
        try insert("content", [
            ("content_id", .int(track.id)), ("title", .text(track.title)), ("bpmx100", .int(0)), ("length", .int(track.sound.length)),
            ("trackNo", .int(track.trackNumber)), ("discNo", .int(track.discNumber)), ("artist_id_artist", artist), ("artist_id_composer", composer),
            ("album_id", album), ("genre_id", genre), ("djComment", .text("")), ("rating", .int(0)), ("releaseYear", .int(track.year)),
            ("dateCreated", .text(track.dateCreated)), ("dateAdded", .text(track.dateAdded)), ("path", .text(track.path)), ("fileName", .text(track.fileName)),
            ("fileSize", .int(track.size)), ("fileType", .int(track.sound.fileType)), ("bitrate", .int(track.sound.bitRate)),
            ("bitDepth", .int(track.sound.bitDepth)), ("samplingRate", .int(track.sound.sampleRate)), ("isrc", .text(track.isrc)), ("djPlayCount", .int(0)),
            ("isHotCueAutoLoadOn", .int(1)), ("isKuvoDeliverStatusOn", .int(1)), ("kuvoDeliveryComment", .text("")),
            ("masterDbId", .int(KeyNewTrack.masterDatabase)), ("masterContentId", .int(track.masterID)), ("analysedBits", .int(0)),
            ("contentLink", .int(KeyNewTrack.contentLink)), ("hasModified", .int(0)), ("cueUpdateCount", .int(0)), ("analysisDataUpdateCount", .int(0)),
            ("informationUpdateCount", .int(0)),
        ])
        try countContents()
    }

    func lastArtwork() throws -> Int { Self.int(try rows("SELECT MAX(image_id) AS id FROM image").first?["id"]) }

    func setArtwork(_ id: Int, path: String, of track: Int) throws {
        if try rows("SELECT 1 FROM image WHERE image_id = ?", [.int(id)]).isEmpty { try insert("image", [("image_id", .int(id)), ("path", .text(path))]) }
        try run("UPDATE content SET image_id = ? WHERE content_id = ?", [.int(id), .int(track)])
    }

    func setAnalysis(_ analysis: KeyAnalysis, of track: Int) throws {
        try run("UPDATE content SET analysisDataFilePath = ?, bpmx100 = ?, key_id = ?, analysedBits = ? WHERE content_id = ?",
                [.text(analysis.path), .int(analysis.tempo), try named("key", analysis.key), .int(analysis.path.isEmpty ? 0 : 41), .int(track)])
    }

    func update(track: Int, size: Int, sound: Sound) throws {
        try run("UPDATE content SET fileSize = ?, length = ?, fileType = ?, bitrate = ?, bitDepth = ?, samplingRate = ? WHERE content_id = ?",
                [size, sound.length, sound.fileType, sound.bitRate, sound.bitDepth, sound.sampleRate, track].map { .int($0) })
    }

    func delete(track: Int) throws {
        try run("DELETE FROM content WHERE content_id = ?", [.int(track)])
        try countContents()
    }

    func isUsed(_ track: Int) throws -> Bool {
        try Self.uses.contains { try !rows("SELECT 1 FROM \($0.0) WHERE \($0.1) = ? LIMIT 1", [.int(track)]).isEmpty }
    }

    private func countContents() throws { try run("UPDATE property SET numberOfContents = (SELECT COUNT(*) FROM content)") }

    func edit(_ playlist: Int, removing: Set<Int>, appending: [Int]) throws {
        if !removing.isEmpty {
            for id in removing { try run("DELETE FROM playlist_content WHERE playlist_id = ? AND content_id = ?", [.int(playlist), .int(id)]) }
            let left = try rows("SELECT rowid AS line FROM playlist_content WHERE playlist_id = ? ORDER BY sequenceNo, rowid", [.int(playlist)])
            for (index, row) in left.enumerated() {
                try run("UPDATE playlist_content SET sequenceNo = ? WHERE rowid = ?", [.int(index + 1), .int(Self.int(row["line"]))])
            }
        }
        var last = Self.int(try rows("SELECT MAX(sequenceNo) AS n FROM playlist_content WHERE playlist_id = ?", [.int(playlist)]).first?["n"])
        for id in appending {
            last += 1
            try insert("playlist_content", [("playlist_id", .int(playlist)), ("content_id", .int(id)), ("sequenceNo", .int(last))])
        }
    }
}
