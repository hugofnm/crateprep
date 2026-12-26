import CoreGraphics
import Foundation
import ImageIO
import SQLCipher
import Testing
@testable import CratePrepCore

@Suite struct RekordboxTests {
    /// A drive with its two libraries, as rekordbox exports them with empty playlists.
    private final class Key {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        var volume: URL { root.appendingPathComponent("CLE") }
        var folder: URL { volume.appendingPathComponent("COM") }
        var backups: URL { root.appendingPathComponent("copies") }
        var one: URL { volume.appendingPathComponent("PIONEER/rekordbox/exportLibrary.db") }
        var device: URL { volume.appendingPathComponent("PIONEER/rekordbox/export.pdb") }
        var link = RekordboxLink(playlist: ["Soirées", "COM"])

        init(version: String = "1000") throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: one.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = ["title", "titleForSearch", "subtitle", "djComment", "releaseDate", "dateCreated", "dateAdded", "path", "fileName", "isrc", "kuvoDeliveryComment", "analysisDataFilePath"].map { "\($0) varchar" }
                + ["bpmx100", "length", "trackNo", "discNo", "artist_id_artist", "artist_id_composer", "album_id", "genre_id", "key_id", "image_id", "rating", "releaseYear", "fileSize", "fileType", "bitrate", "bitDepth", "samplingRate", "djPlayCount", "isHotCueAutoLoadOn", "isKuvoDeliverStatusOn", "masterDbId", "masterContentId", "analysedBits", "contentLink", "hasModified", "cueUpdateCount", "analysisDataUpdateCount", "informationUpdateCount"].map { "\($0) integer" }
            try execute("""
                PRAGMA journal_mode = WAL;
                CREATE TABLE property (deviceName varchar, dbVersion varchar, numberOfContents integer);
                INSERT INTO property VALUES ('CLE', '\(version)', 0);
                CREATE TABLE content (content_id integer primary key, \(content.joined(separator: ", ")));
                CREATE TABLE artist (artist_id integer primary key, name varchar, nameForSearch varchar);
                CREATE TABLE key (key_id integer primary key, name varchar);
                CREATE TABLE image (image_id integer primary key, path varchar);
                CREATE TABLE genre (genre_id integer primary key, name varchar);
                CREATE TABLE album (album_id integer primary key, name varchar, artist_id integer, image_id integer, isComplation integer, nameForSearch varchar);
                CREATE TABLE playlist (playlist_id integer primary key, sequenceNo integer, name varchar, image_id integer, attribute integer, playlist_id_parent integer);
                CREATE TABLE playlist_content (playlist_id integer, content_id integer, sequenceNo integer);
                CREATE TABLE history_content (history_id integer, content_id integer, sequenceNo integer);
                CREATE TABLE myTag_content (myTag_id integer, content_id integer);
                CREATE TABLE cue (cue_id integer primary key, content_id integer);
                CREATE TABLE recommendedLike (content_id_1 integer, content_id_2 integer);
                INSERT INTO playlist VALUES (1, 0, 'Soirées', NULL, 1, 0), (2, 0, 'COM', NULL, 0, 1), (3, 1, 'Other', NULL, 0, 0), (4, 2, 'Double', NULL, 0, 0), (5, 3, 'Double', NULL, 0, 0);
                """)
            try Data(Self.emptyDevice([(1, 0, 0, true, "Soirées"), (7, 1, 0, false, "COM"), (3, 0, 1, false, "Other")])).write(to: device)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// Twenty empty tables, each with its index page and a reserved page after the end of the file, except that of the playlists.
        private static func emptyDevice(_ playlists: [(id: Int, parent: Int, order: Int, isFolder: Bool, name: String)]) -> [UInt8] {
            func le(_ values: [Int]) -> [UInt8] { values.flatMap { [UInt8].le32($0) } }
            func page(_ start: [UInt8], _ end: [UInt8] = []) -> [UInt8] { start + [UInt8](repeating: 0, count: 4096 - start.count - end.count) + end }
            var header = le([0, 4096, 20, 41, 5, 9, 0]), pages: [[UInt8]] = []
            for type in 0..<20 {
                let first = 2 * type + 1, isFull = type == 7
                header += le([type, isFull ? 41 : first + 1, first, isFull ? first + 1 : first])
                pages.append(page(le([0, first, type, first + 1, 1, 0, 0x6400_0000, 0, 0x1FFF_1FFF, 0x03EC, first, isFull ? first + 1 : 0x03FF_FFFF, 0x03FF_FFFF, 0, 0x1FFF_0000])))
                guard isFull else {
                    pages.append(page([]))
                    continue
                }
                var heap: [UInt8] = [], offsets: [UInt8] = []
                for item in playlists {
                    offsets = [UInt8(heap.count & 0xFF), UInt8(heap.count >> 8)] + offsets
                    heap += le([item.parent, 0, item.order, item.id, item.isFolder ? 1 : 0]) + DeviceLibrary.encode(item.name)
                    while heap.count % 4 != 0 { heap.append(0) }
                }
                let count = playlists.count, free = 4096 - 40 - heap.count - 2 * count - 4
                pages.append(page(le([0, first + 1, type, 41, 8, 0, count | count << 13 | 0x2400_0000, free | heap.count << 16, count, 0]) + heap, offsets + [UInt8((1 << count) - 1), 0, 0, 0]))
            }
            return page(header) + pages.joined()
        }

        func execute(_ sql: String) throws {
            var handle: OpaquePointer?
            sqlite3_open(one.path, &handle)
            defer { sqlite3_close(handle) }
            sqlite3_exec(handle, "PRAGMA key = '\(OneLibrary.key)'", nil, nil, nil)
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw RekordboxError.unreadable(String(cString: sqlite3_errmsg(handle))) }
        }

        func rows(_ sql: String) throws -> [[String: String]] { try OneLibrary(one).rows(sql) }
        func openDevice() throws -> DeviceLibrary { try DeviceLibrary([UInt8](Data(contentsOf: device))) }

        private func paths(_ library: KeyLibrary) throws -> [String] {
            let id = try #require(try library.playlists().first { $0.path == link.playlist }?.id), tracks = try library.tracks()
            return try library.entries(of: id).map { id in try #require(tracks.first { $0.id == id }).path }
        }

        /// Files of the playlist, in order, identical in both libraries.
        func listed() throws -> [String] {
            let paths = try paths(OneLibrary(one))
            #expect(try self.paths(openDevice()) == paths)
            let numbers = try rows("SELECT sequenceNo FROM playlist_content WHERE playlist_id = 2 ORDER BY sequenceNo").map { $0["sequenceNo"] }
            #expect(numbers == (0..<paths.count).map { String($0 + 1) })
            #expect(try rows("SELECT numberOfContents FROM property").first?["numberOfContents"] == rows("SELECT COUNT(*) AS n FROM content").first?["n"])
            return paths
        }

        func addFile(_ name: String, in folder: URL? = nil) throws {
            // 0.1 s of silence, as WAV.
            let size = 17_640, target = (folder ?? self.folder).appendingPathComponent(name)
            func bytes(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> (8 * $0) & 0xFF) } }
            var data = Data("RIFF".utf8) + bytes(36 + size, 4) + Data("WAVEfmt ".utf8) + bytes(16, 4) + bytes(1, 2) + bytes(2, 2)
            data += Data(bytes(44_100, 4) + bytes(176_400, 4) + bytes(4, 2) + bytes(16, 2)) + Data("data".utf8) + bytes(size, 4) + Data(count: size)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(data).write(to: target)
        }

        func remove(_ name: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }

        @discardableResult
        func sync(_ order: [(name: String, track: Track)] = [], in folder: URL? = nil, id: String = "A", details: [String: KeyDetails] = [:], force: Bool = false, isRunning: Bool = false) throws -> RekordboxResult {
            let folder = folder ?? self.folder
            let files = try #require(RekordboxSync.files(in: folder, on: volume, order: order))
            let result = try RekordboxSync.apply(link, folder: folder, on: volume, id: id, files: files, details: details, backups: backups, allowsManyRemovals: force, isRunning: { isRunning })
            link.synced = result.synced
            link.volume = id
            return result
        }
    }

    @Test func listsOrdinaryPlaylists() throws {
        let key = try Key()
        #expect(try RekordboxSync.playlists(on: key.volume) == [["Soirées", "COM"], ["Other"]])
        // Two playlists with the same name in the same place: impossible to know which one to follow.
        #expect(try OneLibrary(key.one).playlists().map(\.path) == [["Soirées", "COM"], ["Other"]])
        #expect(throws: RekordboxError.notExported) { try RekordboxSync.playlists(on: key.backups) }
    }

    @Test func followsTheFolder() throws {
        let key = try Key()
        for name in ["a.wav", "b.wav", "sous/c.wav"] { try key.addFile(name) }
        var track = Track(songID: "1", title: "Bé", artist: "Dj Ōmega", album: "Album")
        track.genre = "House"
        track.releaseDate = "2020-05-01"
        // The order of the playlist first, then the other files.
        #expect(try key.sync([("b.wav", track)]).added == 3)
        #expect(try key.listed() == ["/COM/b.wav", "/COM/a.wav", "/COM/sous/c.wav"])
        let row = try #require(try key.rows("SELECT c.*, a.name AS artist, g.name AS genre FROM content c JOIN artist a ON artist_id = artist_id_artist JOIN genre g USING (genre_id)").first)
        #expect(row["title"] == "Bé" && row["artist"] == "Dj Ōmega" && row["genre"] == "House" && row["releaseYear"] == "2020")
        #expect(row["fileType"] == "11" && row["samplingRate"] == "44100" && row["bitrate"] == "1411" && row["fileName"] == "b.wav")

        // Nothing to do: no file on the drive is rewritten.
        let before = try Data(contentsOf: key.device)
        #expect(try key.sync().added == 0)
        #expect(try Data(contentsOf: key.device) == before)

        try key.remove("a.wav")
        #expect(try key.sync().removed == 1)
        #expect(try key.listed() == ["/COM/b.wav", "/COM/sous/c.wav"])
        // The file no longer exists: its track leaves the drive.
        #expect(try key.openDevice().tracks().count == 2 && key.rows("SELECT content_id FROM content").count == 2)
        try key.addFile("a.wav")
        #expect(try key.sync().added == 1)
        #expect(try key.listed() == ["/COM/b.wav", "/COM/sous/c.wav", "/COM/a.wav"])
    }

    @Test func fillsManyPages() throws {
        let key = try Key(), names = (0..<700).map { String(format: "%03d é.wav", $0) }
        for name in names { try key.addFile(name) }
        #expect(try key.sync().added == 700)
        #expect(try key.listed() == names.map { "/COM/\($0)" })
        for name in names.prefix(300) { try key.remove(name) }
        #expect(try key.sync().removed == 300)
        #expect(try key.listed() == names.dropFirst(300).map { "/COM/\($0)" })
    }

    @Test func respectsWhatIsDoneInRekordbox() throws {
        let key = try Key()
        for name in ["a.wav", "b.wav"] { try key.addFile(name) }
        try key.sync()
        // A track from elsewhere added by hand, and another one removed by hand.
        try key.execute("""
            INSERT INTO content (content_id, path) VALUES (90, '/Contents/x.mp3');
            DELETE FROM playlist_content WHERE sequenceNo = 2;
            INSERT INTO playlist_content VALUES (2, 90, 2);
            """)
        try key.sync()
        #expect(try key.rows("SELECT content_id FROM playlist_content ORDER BY sequenceNo").map { $0["content_id"] } == ["1", "90"])
        #expect(try key.openDevice().entries(of: 7) == [1, 2])

        // The same drive after formatting: everything comes back to it.
        #expect(try key.sync(id: "B").added == 1)
    }

    /// Tracks deleted from the drive in rekordbox only come back with the user's consent.
    @Test func putsBackWithdrawnFiles() throws {
        let key = try Key(), empty = try Data(contentsOf: key.device), emptyOne = try Data(contentsOf: key.one)
        for name in ["b.wav"] { try key.addFile(name) }
        try key.sync()
        let device = try Data(contentsOf: key.device), one = try Data(contentsOf: key.one)
        #expect(device != empty && one != emptyOne)
        try key.addFile("a.wav")
        try key.sync()
        // rekordbox deletes "a" from both libraries, the file stays.
        try device.write(to: key.device)
        try key.execute("DELETE FROM playlist_content WHERE content_id = 2; DELETE FROM content WHERE content_id = 2; UPDATE property SET numberOfContents = 1")
        func withdrawn(_ id: String = "A") throws -> Set<String> {
            RekordboxSync.withdrawn(key.link, on: key.volume, id: id, files: try #require(RekordboxSync.files(in: key.folder, on: key.volume)))
        }
        #expect(try key.sync().added == 0)
        #expect(try key.listed() == ["/COM/b.wav"] && withdrawn() == ["/COM/a.wav"] && withdrawn("B").isEmpty)
        key.link.synced.subtract(try withdrawn())
        #expect(try key.sync().added == 1)
        #expect(try key.listed() == ["/COM/b.wav", "/COM/a.wav"] && withdrawn().isEmpty)
    }

    @Test func reusesATrackAlreadyOnTheKey() throws {
        let key = try Key(), name = "e\u{301}te\u{301}.wav"
        try key.addFile(name)
        // The same accent, written differently in rekordbox, and another identifier in only one library.
        try key.execute("INSERT INTO content (content_id, path, title, analysisDataFilePath) VALUES (9, '/COM/\(name.precomposedStringWithCanonicalMapping)', 'avec mes cues', '/PIONEER/x.DAT'); UPDATE property SET numberOfContents = 1")
        try key.sync()
        #expect(try key.listed().count == 1)
        #expect(try key.rows("SELECT title FROM content").map { $0["title"] } == ["avec mes cues"])
        // An analysed track keeps its record even without a file.
        try key.remove(name)
        #expect(try key.sync().removed == 1)
        #expect(try key.rows("SELECT content_id FROM content").count == 1)
        #expect(try key.openDevice().tracks().isEmpty)
    }

    @Test func followsAReplacedFile() throws {
        let key = try Key(), file = key.folder.appendingPathComponent("a.wav")
        for name in ["a.wav", "b.wav"] { try key.addFile(name) }
        try key.sync()
        #expect(RekordboxSync.isUpToDate(key.link, folder: key.folder, on: key.volume, id: "A", files: try #require(RekordboxSync.files(in: key.folder, on: key.volume))))
        try Data([UInt8](Data(contentsOf: file)).dropLast(8820)).write(to: file)
        #expect(!RekordboxSync.isUpToDate(key.link, folder: key.folder, on: key.volume, id: "A", files: try #require(RekordboxSync.files(in: key.folder, on: key.volume))))
        try key.sync()
        #expect(try key.listed() == ["/COM/a.wav", "/COM/b.wav"])
        #expect(try key.rows("SELECT fileSize FROM content ORDER BY content_id").map { $0["fileSize"] } == ["8864", "17684"])
        #expect(try key.openDevice().tracks().map(\.size) == [8864, 17684])
    }

    /// A red image in an ID3 block, as in the files filed by the app.
    private func addCover(to file: URL) throws {
        let context = try #require(CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        let output = NSMutableData(), target = try #require(CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        CGImageDestinationFinalize(target)
        var tag = [UInt8].code("ID3") + [3, 0, 0, 0, 0, 0, 0] + [UInt8].code("APIC") + [0, 0, 0, 0, 0, 0, 0] + [UInt8].code("image/jpeg") + [0, 3, 0] + [UInt8](output as Data)
        if tag.count % 2 == 1 { tag.append(0) }
        try Data([UInt8](Data(contentsOf: file)) + [UInt8].code("ID3 ") + [UInt8].le32(tag.count) + tag).write(to: file)
    }

    @Test func completesWithCoversAndAnalyses() async throws {
        let key = try Key(), mac = key.root.appendingPathComponent("mac"), master = mac.appendingPathComponent("master.db"), names = ["a.wav", "b.wav", "c é.wav"]
        for name in names { try key.addFile(name) }
        try addCover(to: key.folder.appendingPathComponent("a.wav"))
        try key.sync()
        #expect(RekordboxSync.unanalysed(key.link, on: key.volume) == 3)

        // The Mac's collection has analysed two files; the last one has changed size since.
        let share = mac.appendingPathComponent("share/PIONEER/x")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        let section = [UInt8].code("PQTZ") + [UInt8].be32(12) + [UInt8].be32(12), path = [UInt8].code("PPTH") + [UInt8].be32(16) + [UInt8].be32(20) + [UInt8].be32(4) + [0, 47, 0, 0]
        let analysis = [UInt8].code("PMAI") + [UInt8].be32(28) + [UInt8].be32(60) + [UInt8](repeating: 0, count: 16) + path + section
        for ext in ["DAT", "EXT"] { try Data(analysis).write(to: share.appendingPathComponent("ANLZ0000.\(ext)")) }
        var handle: OpaquePointer?
        sqlite3_open(master.path, &handle)
        sqlite3_exec(handle, "PRAGMA key = '\(MacCollection.key)'", nil, nil, nil)
        let size = try Data(contentsOf: key.folder.appendingPathComponent("c é.wav")).count
        #expect(sqlite3_exec(handle, """
            CREATE TABLE djmdContent (FolderPath, FileSize, BPM, AnalysisDataPath, KeyID, rb_local_deleted);
            CREATE TABLE djmdKey (ID, ScaleName); INSERT INTO djmdKey VALUES ('9', 'Am');
            INSERT INTO djmdContent VALUES ('/elsewhere/c é.wav', \(size), 12800, '/PIONEER/x/ANLZ0000.DAT', '9', 0), ('/x/b.wav', 5, 12000, '/PIONEER/x/ANLZ0000.DAT', '9', 0);
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)

        func details() async throws -> [String: KeyDetails] { await RekordboxSync.details(for: try #require(RekordboxSync.files(in: key.folder, on: key.volume)), link: key.link, on: key.volume, collection: master) }
        func waiting() throws -> Int { try RekordboxSync.waitingForAnalysis(try #require(RekordboxSync.files(in: key.folder, on: key.volume)), on: key.volume, collection: master).all.count }
        // The one the collection already knows does not need to go through rekordbox again.
        #expect(try waiting() == 2)
        let before = try Data(contentsOf: master)
        #expect(try key.sync(details: await details()).completed == 2)
        #expect(try Data(contentsOf: master) == before)
        // The analysed row is rewritten further on without changing the playlist.
        #expect(try key.listed() == names.map { "/COM/\($0)" })
        #expect(RekordboxSync.unanalysed(key.link, on: key.volume) == 2)
        for tracks in [try key.openDevice().tracks(), try OneLibrary(key.one).tracks()] {
            #expect(tracks.filter(\.isAnalysed).map(\.path) == ["/COM/c é.wav"] && tracks.filter(\.hasArtwork).map(\.path) == ["/COM/a.wav"])
        }
        let row = try #require(try key.rows("SELECT bpmx100, k.name AS scale, analysisDataFilePath AS path FROM content JOIN key k USING (key_id)").first)
        #expect(row["bpmx100"] == "12800" && row["scale"] == "Am")
        let copied = [UInt8](try Data(contentsOf: key.volume.appendingPathComponent(try #require(row["path"]))))
        #expect(copied.be32(8) == copied.count && Array(copied.suffix(12)) == section)
        #expect(String(decoding: copied[44..<44 + 24].map { $0 }.chunked(), as: UTF16.self) == "/COM/c é.wav")
        #expect(FileManager.default.fileExists(atPath: key.volume.path + "/PIONEER/Artwork/00001/a1.jpg") && FileManager.default.fileExists(atPath: key.volume.path + "/PIONEER/Artwork/00001/a1_m.jpg"))
        #expect(try await details().isEmpty)
        #expect(try waiting() == 2)

        // A new sound under the same name: the old analysis no longer applies.
        let file = key.folder.appendingPathComponent("c é.wav")
        try Data([UInt8](Data(contentsOf: file)).dropLast(400)).write(to: file)
        try key.sync(details: await details())
        #expect(RekordboxSync.unanalysed(key.link, on: key.volume) == 3)

        // rekordbox knows this file: to be reanalysed, then recognized despite the old size.
        sqlite3_open(master.path, &handle)
        sqlite3_exec(handle, "PRAGMA key = '\(MacCollection.key)'", nil, nil, nil)
        #expect(sqlite3_exec(handle, "UPDATE djmdContent SET FolderPath = '\(file.path)' WHERE FileSize > 5", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        func date(_ offset: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(offset)], ofItemAtPath: share.appendingPathComponent("ANLZ0000.DAT").path)
        }
        func needs() throws -> AnalysisNeeds { try RekordboxSync.waitingForAnalysis(try #require(RekordboxSync.files(in: key.folder, on: key.volume)), on: key.volume, collection: master) }
        try date(-3600)
        #expect(try needs().known.count == 1 && needs().new.count == 2)
        #expect(try await details()["/COM/c é.wav"]?.analysis == nil)
        try date(3600)
        #expect(try needs().known.isEmpty)
        try key.sync(details: await details())
        #expect(RekordboxSync.unanalysed(key.link, on: key.volume) == 2)
    }

    @Test func readsCompactRows() throws {
        let key = try Key()
        try key.addFile("a.wav")
        try key.sync()
        // rekordbox rewrites a short row with one-byte positions.
        var bytes = [UInt8](try Data(contentsOf: key.device))
        let at = 2 * 4096 + 40, row = Array(bytes[at..<at + 300]), first = 136, offsets = (0..<21).map { Int(row[94 + 2 * $0]) | Int(row[95 + 2 * $0]) << 8 }
        let compact = [0x20, 0] + row[2..<92] + [3] + offsets.map { UInt8($0 - first + 114) } + row[first..<278]
        bytes.replaceSubrange(at..<at + compact.count, with: compact)
        try Data(bytes).write(to: key.device)
        let library = try key.openDevice()
        #expect(try library.tracks().map(\.path) == ["/COM/a.wav"])
        try library.setAnalysis(KeyAnalysis(path: "/PIONEER/x.DAT", tempo: 12000, key: "Am", date: ""), of: 1)
        let track = try #require(try DeviceLibrary(library.finished()).tracks().first)
        #expect(track.path == "/COM/a.wav" && track.isAnalysed && track.isOurs)
    }

    @Test func asksBeforeManyRemovals() throws {
        let key = try Key(), names = (0..<8).map { "\($0).wav" }
        for name in names { try key.addFile(name) }
        try key.sync()
        for name in names.dropFirst() { try key.remove(name) }
        for _ in 0..<2 {
            let result = try key.sync()
            #expect(result.withheld == 7 && result.removed == 0)
        }
        #expect(try key.listed().count == 8)
        #expect(try key.sync(force: true).removed == 7)
        #expect(try key.listed() == ["/COM/0.wav"])
        // An unreadable folder does not pass for an empty one.
        #expect(RekordboxSync.files(in: key.volume.appendingPathComponent("absent"), on: key.volume) == nil)
    }

    @Test func followsAnotherFolder() throws {
        let key = try Key(), other = key.volume.appendingPathComponent("OTHER")
        try key.addFile("a.wav")
        try key.sync()
        try key.addFile("a.wav", in: other)
        let result = try key.sync(in: other)
        #expect(result.added == 1 && result.removed == 1)
        #expect(try key.listed() == ["/OTHER/a.wav"])
    }

    @Test func changesNothingWhenInDoubt() throws {
        let key = try Key()
        try key.addFile("a.wav")
        let before = try Data(contentsOf: key.device)
        #expect(throws: RekordboxError.isRunning) { try key.sync(isRunning: true) }
        // The track is written, then adding it to the playlist fails.
        try key.execute("CREATE TRIGGER panne BEFORE INSERT ON playlist_content BEGIN SELECT RAISE(ABORT, 'panne'); END")
        #expect(throws: RekordboxError.self) { try key.sync() }
        #expect(try key.rows("SELECT content_id FROM content").isEmpty)
        try key.execute("DROP TRIGGER panne")

        // A page that points to itself.
        var broken = [UInt8](before)
        broken.replaceSubrange(15 * 4096 + 12..<15 * 4096 + 16, with: [UInt8].le32(15))
        try Data(broken).write(to: key.device)
        #expect(throws: RekordboxError.damaged) { try key.sync() }
        #expect(try key.rows("SELECT content_id FROM content").isEmpty)
        #expect(try Data(contentsOf: key.device) == Data(broken))
        try before.write(to: key.device)

        key.link.playlist = ["absente"]
        #expect(throws: RekordboxError.playlistGone) { try key.sync() }
        #expect(try Data(contentsOf: key.device) == before)
        let recent = try Key(version: "2000")
        #expect(throws: RekordboxError.unknownVersion) { try recent.sync() }
    }

    @Test func worksWithASingleLibrary() throws {
        let old = try Key(), new = try Key()
        try FileManager.default.removeItem(at: old.one)
        try FileManager.default.removeItem(at: new.device)
        for key in [old, new] {
            try key.addFile("a.wav")
            #expect(try key.sync().added == 1)
        }
        #expect(try old.openDevice().entries(of: 7) == [1])
        #expect(!FileManager.default.fileExists(atPath: old.one.path) && !FileManager.default.fileExists(atPath: new.device.path))
    }

    @Test func keepsTenBackups() throws {
        let key = try Key()
        for index in 0..<12 {
            try key.addFile("\(index).wav")
            try key.sync()
        }
        let copies = try FileManager.default.contentsOfDirectory(atPath: key.backups.path).sorted()
        #expect(copies.count == 10)
        // The most recent one precedes the last write, in both libraries.
        let last = key.backups.appendingPathComponent(try #require(copies.last))
        #expect(try DeviceLibrary([UInt8](Data(contentsOf: last.appendingPathComponent("export.pdb")))).entries(of: 7).count == 11)
        #expect(try OneLibrary(last.appendingPathComponent("exportLibrary.db")).entries(of: 2).count == 11)
    }

    @Test func skipsUnreadableAndUnfinishedFiles() async throws {
        let key = try Key()
        try key.addFile("a.wav")
        try Data("rien".utf8).write(to: key.folder.appendingPathComponent("b.mp3"))
        let files = try #require(RekordboxSync.files(in: key.folder, on: key.volume))
        let prepared = await RekordboxSync.prepare(files, for: key.link, settling: 0)
        #expect(prepared.ready.map(\.path) == ["/COM/a.wav"] && prepared.unreadable == ["/COM/b.mp3"] && !prepared.isSettling)
        let early = await RekordboxSync.prepare(files, for: key.link)
        #expect(early.ready.isEmpty && early.isSettling)
    }
}

private extension [UInt8] {
    /// Pairs of bytes, most significant first.
    func chunked() -> [UInt16] { stride(from: 0, to: count - 1, by: 2).map { UInt16(self[$0]) << 8 | UInt16(self[$0 + 1]) } }
}
