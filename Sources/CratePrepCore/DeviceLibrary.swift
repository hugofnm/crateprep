import Foundation

/// `export.pdb`, la bibliothèque de la clé que lisent la plupart des platines.
///
/// Le fichier est une suite de pages de 4 Ko. Chaque table est une chaîne de pages : la première sert d'index, les suivantes portent
/// les lignes au début et leurs positions à la fin, par groupes de seize. Format décrit sur djl-analysis.deepsymmetry.org.
final class DeviceLibrary: KeyLibrary {
    enum Table: Int, CaseIterable { case tracks = 0, genres, artists, albums, keys = 5, playlists = 7, entries = 8, artworks = 13 }

    private struct Place: Hashable { var page: Int, index: Int }

    private static let pageSize = 4096, header = 40, none = 0x03FF_FFFF
    private static let historyEntries = 12
    private(set) var bytes: [UInt8]
    /// Position, dans l'en-tête, de la description de chaque table.
    private var pointers: [Int: Int] = [:]
    /// Lignes touchées depuis l'ouverture, par page.
    private var touched: [Int: Set<Int>] = [:]
    var isChanged: Bool { !touched.isEmpty }

    init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        guard bytes.count >= Self.pageSize, bytes.count % Self.pageSize == 0, bytes.le32(4) == Self.pageSize, (1...64).contains(bytes.le32(8)) else {
            throw RekordboxError.unknownVersion
        }
        for index in 0..<bytes.le32(8) { pointers[bytes.le32(28 + 16 * index)] = 28 + 16 * index }
        guard Table.allCases.allSatisfy({ pointers[$0.rawValue] != nil }) else { throw RekordboxError.unknownVersion }
        for table in pointers.keys { try check(table) }
    }

    // MARK: - Pages

    private func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
    private func u32(_ i: Int) -> Int { bytes.le32(i) }
    private func set16(_ i: Int, _ value: Int) { bytes.replaceSubrange(i..<i + 2, with: [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)]) }
    private func set32(_ i: Int, _ value: Int) { bytes.replaceSubrange(i..<i + 4, with: [UInt8].le32(value)) }

    private func isData(_ page: Int) -> Bool { bytes[page * Self.pageSize + 27] & 0x40 == 0 }
    /// Lignes jamais écrites dans la page, effacées comprises, et lignes encore présentes.
    private func counts(_ page: Int) -> (all: Int, present: Int) {
        let packed = u32(page * Self.pageSize + 24) & 0xFF_FFFF
        return (packed & 0x1FFF, packed >> 13)
    }
    private func setCounts(_ page: Int, _ counts: (all: Int, present: Int)) {
        let packed = counts.all | counts.present << 13, at = page * Self.pageSize + 24
        bytes.replaceSubrange(at..<at + 3, with: [UInt8].le32(packed).prefix(3))
    }
    /// Fin d'un groupe de seize lignes : les positions la précèdent, en remontant.
    private func group(_ place: Place) -> Int { (place.page + 1) * Self.pageSize - 36 * (place.index / 16) }
    private func isPresent(_ place: Place) -> Bool { u16(group(place) - 4) >> (place.index % 16) & 1 == 1 }
    private func row(_ place: Place) -> Int { place.page * Self.pageSize + Self.header + u16(group(place) - 6 - 2 * (place.index % 16)) }
    private static func indexSize(_ rows: Int) -> Int { rows * 2 + (rows + 15) / 16 * 4 }

    /// Les pages d'une table, dans l'ordre.
    private func pages(_ table: Int) throws -> [Int] {
        guard let pointer = pointers[table] else { return [] }
        let last = u32(pointer + 12)
        var page = u32(pointer + 8), found: [Int] = [], seen: Set<Int> = []
        while true {
            guard page > 0, (page + 1) * Self.pageSize <= bytes.count, seen.insert(page).inserted, u32(page * Self.pageSize + 4) == page,
                  u32(page * Self.pageSize + 8) == table else { throw RekordboxError.damaged }
            found.append(page)
            if page == last { return found }
            page = u32(page * Self.pageSize + 12)
        }
    }

    private func check(_ table: Int) throws {
        for page in try pages(table) where isData(page) {
            let start = page * Self.pageSize, count = counts(page).all, used = u16(start + 30)
            guard Self.header + used + Self.indexSize(count) <= Self.pageSize else { throw RekordboxError.damaged }
            for index in 0..<count where isPresent(Place(page: page, index: index)) {
                guard row(Place(page: page, index: index)) < start + Self.header + used else { throw RekordboxError.damaged }
            }
        }
    }

    private func places(_ table: Int) throws -> [Place] {
        try pages(table).filter(isData).flatMap { page in (0..<counts(page).all).map { Place(page: page, index: $0) }.filter(isPresent) }
    }

    private func places(_ table: Table) throws -> [Place] { try places(table.rawValue) }

    /// Ajoute une ligne à la fin de la table. `make` reçoit le rang de la ligne dans sa page.
    private func append(to table: Table, _ make: (Int) -> [UInt8]) throws {
        let pointer = pointers[table.rawValue]!
        var page = u32(pointer + 12)
        let size = (make(0).count + 3) / 4 * 4
        func fits() -> Bool {
            let used = u16(page * Self.pageSize + 30), count = counts(page).all
            return Self.header + used + size + Self.indexSize(count + 1) <= Self.pageSize && count < 0x7FF
        }
        if !isData(page) || !fits() {
            page = try addPage(to: table)
            guard fits() else { throw RekordboxError.unreadable("morceau trop long") }
        }
        let start = page * Self.pageSize, used = u16(start + 30), old = counts(page), place = Place(page: page, index: old.all)
        let data = make(old.all)
        bytes.replaceSubrange(start + Self.header + used..<start + Self.header + used + data.count, with: data)
        set16(group(place) - 6 - 2 * (place.index % 16), used)
        set16(group(place) - 4, u16(group(place) - 4) | 1 << (place.index % 16))
        setCounts(page, (old.all + 1, old.present + 1))
        set16(start + 30, used + size)
        set16(start + 28, Self.pageSize - Self.header - used - size - Self.indexSize(old.all + 1))
        touched[page, default: []].insert(place.index)
    }

    /// Utilise la page réservée à la table, et en réserve une autre en fin de fichier.
    private func addPage(to table: Table) throws -> Int {
        let pointer = pointers[table.rawValue]!, page = u32(pointer + 4), last = u32(pointer + 12), next = u32(12)
        let start = page * Self.pageSize
        // Une page réservée ne doit appartenir à aucune table.
        let taken = try pointers.keys.flatMap { try pages($0) }
        guard page > 0, page < next, next < 1 << 20, !taken.contains(page) else { throw RekordboxError.damaged }
        if bytes.count < start + Self.pageSize { bytes += [UInt8](repeating: 0, count: start + Self.pageSize - bytes.count) }
        bytes.replaceSubrange(start..<start + Self.pageSize, with: repeatElement(0, count: Self.pageSize))
        set32(start + 4, page)
        set32(start + 8, table.rawValue)
        set32(start + 12, next)
        bytes[start + 27] = 0x24
        set32(last * Self.pageSize + 12, page)
        // L'index d'une table vide ne désigne aucune page.
        if !isData(last), u32(last * Self.pageSize + 44) == Self.none { set32(last * Self.pageSize + 44, page) }
        set32(pointer + 4, next)
        set32(pointer + 12, page)
        set32(12, next + 1)
        return page
    }

    private func erase(_ place: Place) {
        set16(group(place) - 4, u16(group(place) - 4) & ~(1 << (place.index % 16)))
        let old = counts(place.page)
        setCounts(place.page, (old.all, old.present - 1))
        touched[place.page, default: []].insert(place.index)
    }

    /// Le fichier à écrire : les pages modifiées portent la trace de l'opération, comme celles de rekordbox.
    func finished() -> [UInt8] {
        for (page, rows) in touched.sorted(by: { $0.key < $1.key }) {
            let start = page * Self.pageSize, sequence = u32(20)
            set32(start + 16, sequence)
            set32(20, sequence + 1)
            set16(start + 32, rows.count)
            set16(start + 34, rows.min() ?? 0)
            for first in stride(from: 0, to: counts(page).all, by: 16) {
                set16(group(Place(page: page, index: first)) - 2, rows.filter { $0 / 16 == first / 16 }.reduce(0) { $0 | 1 << ($1 % 16) })
            }
        }
        touched = [:]
        return bytes
    }

    // MARK: - Textes

    private func text(_ i: Int) throws -> String {
        let limit = bytes.count
        guard i < limit else { throw RekordboxError.damaged }
        let kind = Int(bytes[i])
        if kind & 1 == 1 {
            guard kind >> 1 >= 1, i + kind >> 1 <= limit else { throw RekordboxError.damaged }
            return String(decoding: bytes[i + 1..<i + (kind >> 1)], as: UTF8.self)
        }
        guard i + 4 <= limit, case let end = i + u16(i + 1), end >= i + 4, end <= limit else { throw RekordboxError.damaged }
        if kind == 0x90 { return String(decoding: stride(from: i + 4, to: end - 1, by: 2).map { UInt16(u16($0)) }, as: UTF16.self) }
        return String(decoding: bytes[i + 4..<end], as: UTF8.self)
    }

    static func encode(_ text: String) -> [UInt8] {
        // Une ligne doit tenir dans une page.
        let text = String(text.prefix(255))
        if text.utf8.allSatisfy({ $0 < 128 }) {
            let characters = [UInt8](text.utf8)
            if characters.count < 127 { return [UInt8((characters.count + 1) << 1 | 1)] + characters }
            return [0x40] + [UInt8].le32(characters.count + 4).prefix(2) + [0] + characters
        }
        let units = text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        return [0x90] + [UInt8].le32(units.count + 4).prefix(2) + [0] + units
    }

    /// Nom placé après `head`, dont le dernier octet indique la position : les textes longs commencent sur un multiple de 4.
    private static func named(_ head: [UInt8], _ name: String) -> [UInt8] {
        let text = encode(name)
        var row = head + [0]
        if text[0] & 1 == 0 { while row.count % 4 != 0 { row.append(0) } }
        row[head.count] = UInt8(row.count)
        return row + text
    }

    private static func le16(_ value: Int) -> [UInt8] { Array([UInt8].le32(value).prefix(2)) }

    // MARK: - Lecture

    func nodes() throws -> [KeyNode] {
        try places(.playlists).map(row).map { at in
            (u32(at + 8), KeyNode(id: u32(at + 12), parent: u32(at), name: try text(at + 20), kind: u32(at + 16) == 0 ? .playlist : .folder))
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Place d'un texte d'un morceau. rekordbox note les positions sur un octet quand toute la ligne est courte.
    private func string(_ index: Int, of at: Int) -> Int { at + (u16(at) & 4 == 0 ? Int(bytes[at + 93 + index]) : u16(at + 94 + 2 * index)) }

    func tracks() throws -> [KeyTrack] {
        try places(.tracks).map(row).map { at in
            KeyTrack(id: u32(at + 72), path: try text(string(20, of: at)), isAnalysed: try !text(string(14, of: at)).isEmpty, hasArtwork: u32(at + 28) > 0,
                     isOurs: u32(at + 24) == KeyNewTrack.masterDatabase, size: u32(at + 16))
        }
    }

    private func entryPlaces(of playlist: Int) throws -> [Place] {
        try places(.entries).filter { u32(row($0) + 8) == playlist }.sorted { u32(row($0)) < u32(row($1)) }
    }

    func entries(of playlist: Int) throws -> [Int] { try entryPlaces(of: playlist).map { u32(row($0) + 4) } }

    // MARK: - Écriture

    /// Identifiant de la ligne qui porte ce nom, créée au besoin ; 0 sans nom.
    private func identifier(_ table: Table, _ name: String?, idAt: Int, matches: (Int) throws -> Bool, make: (Int, Int, String) -> [UInt8]) throws -> Int {
        guard let name, !name.isEmpty else { return 0 }
        let rows = try places(table).map(row)
        if let found = try rows.first(where: matches) { return u32(found + idAt) }
        let id = (rows.map { u32($0 + idAt) }.max() ?? 0) + 1
        try append(to: table) { make($0, id, name) }
        return id
    }

    /// Nom d'un artiste ou d'un album ; `near` est la place de sa position, sur un octet ou deux selon la ligne.
    private func name(_ at: Int, near: Int) throws -> String {
        try text(at + (u16(at) & 4 == 0 ? Int(bytes[at + near]) : u16(at + near + 1)))
    }

    private func artist(_ name: String?) throws -> Int {
        try identifier(.artists, name, idAt: 4, matches: { try self.name($0, near: 9) == name }) { index, id, name in
            Self.named(Self.le16(0x60) + Self.le16(index * 0x20) + [UInt8].le32(id) + [3], name)
        }
    }

    func add(_ track: KeyNewTrack) throws {
        let artist = try self.artist(track.artist), albumArtist = try self.artist(track.albumArtist), composer = try self.artist(track.composer)
        let album = try identifier(.albums, track.album, idAt: 12, matches: { try u32($0 + 8) == albumArtist && name($0, near: 21) == track.album }) { index, id, name in
            Self.named(Self.le16(0x80) + Self.le16(index * 0x20) + [UInt8].le32(0) + [UInt8].le32(albumArtist) + [UInt8].le32(id) + [UInt8].le32(0) + [3], name)
        }
        let genre = try identifier(.genres, track.genre, idAt: 0, matches: { try text($0 + 4) == track.genre }) { _, id, name in [UInt8].le32(id) + Self.encode(name) }
        let isrc: [UInt8] = track.isrc.count == 12 && track.isrc.utf8.count == 12 ? [0x90, 18, 0, 0, 3] + [UInt8](track.isrc.utf8) + [0] : Self.encode("")
        let texts = [isrc, Self.encode(""), Self.encode("1"), Self.encode("1"), Self.encode(""), Self.encode(""), Self.encode("ON"), Self.encode("ON"),
                     Self.encode(""), Self.encode(""), Self.encode(track.dateAdded), Self.encode(""), Self.encode(""), Self.encode(""),
                     // Chemin et date de l'analyse : seul rekordbox peut la faire.
                     Self.encode(""), Self.encode(""), Self.encode(""), Self.encode(track.title), Self.encode(""), Self.encode(track.fileName), Self.encode(track.path)]
        try append(to: .tracks) { index in
            let first: [[UInt8]] = [Self.le16(0x24), Self.le16(index * 0x20)]
                + [KeyNewTrack.contentLink, track.sound.sampleRate, composer, track.size, track.masterID, KeyNewTrack.masterDatabase, 0, 0, 0, 0, 0,
                   track.sound.bitRate, track.trackNumber, 0, genre, album, artist, track.id].map { [UInt8].le32($0) }
            let second = [track.discNumber, 0, track.year, track.sound.bitDepth, track.sound.length, 0x29, 0, track.sound.fileType, 3].map(Self.le16)
            return Self.trackRow(Array((first + second).joined()), texts)
        }
    }

    /// Champs fixes, positions des textes, puis textes.
    private static func trackRow(_ head: [UInt8], _ texts: [[UInt8]]) -> [UInt8] {
        let base = head.count + 2 * texts.count
        var offsets: [UInt8] = [], strings: [UInt8] = []
        for text in texts {
            if text[0] & 1 == 0 { while (base + strings.count) % 4 != 0 { strings.append(0) } }
            offsets += le16(base + strings.count)
            strings += text
        }
        // rekordbox laisse un peu de place pour modifier la ligne sans la déplacer.
        return head + offsets + strings + [UInt8](repeating: 0, count: 44)
    }

    func lastArtwork() throws -> Int { try places(.artworks).map { u32(row($0)) }.max() ?? 0 }

    func setArtwork(_ id: Int, path: String, of track: Int) throws {
        if try !places(.artworks).contains(where: { u32(row($0)) == id }) {
            try append(to: .artworks) { _ in [UInt8].le32(id) + Self.encode(path) }
        }
        for place in try places(.tracks) where u32(row(place) + 72) == track {
            set32(row(place) + 28, id)
            touched[place.page, default: []].insert(place.index)
        }
    }

    /// Les textes changent de longueur : la ligne est réécrite en fin de table, comme le fait rekordbox.
    func setAnalysis(_ analysis: KeyAnalysis, of track: Int) throws {
        guard let place = try places(.tracks).first(where: { u32(row($0) + 72) == track }) else { return }
        let key = try identifier(.keys, analysis.key, idAt: 0, matches: { try text($0 + 8) == analysis.key }) { _, id, name in
            [UInt8].le32(id) + [UInt8].le32(id) + Self.encode(name)
        }
        let at = row(place)
        set32(at + 32, key)
        set32(at + 56, analysis.tempo)
        var texts = try (0..<21).map { index -> [UInt8] in
            let start = string(index, of: at)
            guard start < bytes.count else { throw RekordboxError.damaged }
            let length = bytes[start] & 1 == 1 ? Int(bytes[start]) >> 1 : start + 4 <= bytes.count ? u16(start + 1) : 0
            guard length > 0, start + length <= bytes.count else { throw RekordboxError.damaged }
            return Array(bytes[start..<start + length])
        }
        texts[14] = Self.encode(analysis.path)
        texts[15] = Self.encode(analysis.date)
        var head = Array(bytes[at..<at + 92]) + Self.le16(3)
        // La nouvelle ligne note toujours les positions sur deux octets.
        head.replaceSubrange(0..<2, with: Self.le16(0x24))
        try append(to: .tracks) { index in
            head.replaceSubrange(2..<4, with: Self.le16(index * 0x20))
            return Self.trackRow(head, texts)
        }
        erase(place)
    }

    func update(track: Int, size: Int, sound: Sound) throws {
        for place in try places(.tracks) where u32(row(place) + 72) == track {
            let at = row(place)
            set32(at + 8, sound.sampleRate)
            set32(at + 16, size)
            set32(at + 48, sound.bitRate)
            set16(at + 82, sound.bitDepth)
            set16(at + 84, sound.length)
            set16(at + 90, sound.fileType)
            touched[place.page, default: []].insert(place.index)
        }
    }

    func delete(track: Int) throws { for place in try places(.tracks) where u32(row(place) + 72) == track { erase(place) } }

    func isUsed(_ track: Int) throws -> Bool {
        try places(.entries).contains { u32(row($0) + 4) == track } || places(Self.historyEntries).contains { u32(row($0)) == track }
    }

    func edit(_ playlist: Int, removing: Set<Int>, appending: [Int]) throws {
        var count = 0
        for place in try entryPlaces(of: playlist) {
            if removing.contains(u32(row(place) + 4)) {
                erase(place)
                continue
            }
            count += 1
            if !removing.isEmpty, u32(row(place)) != count {
                set32(row(place), count)
                touched[place.page, default: []].insert(place.index)
            }
        }
        for id in appending {
            count += 1
            try append(to: .entries) { _ in [UInt8].le32(count) + [UInt8].le32(id) + [UInt8].le32(playlist) }
        }
    }
}
