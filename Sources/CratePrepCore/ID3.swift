import Foundation

/// Valeurs écrites dans un fichier. Les champs vides laissent intact ce qui s'y trouve déjà.
public struct TagValues: Sendable {
    public var title: String
    public var artist: String
    public var album: String?
    public var albumArtist: String?
    public var genre: String?
    public var date: String?
    public var composer: String?
    public var trackNumber: Int?
    public var trackCount: Int?
    public var discNumber: Int?
    public var discCount: Int?
    public var jpegArtwork: [UInt8]?

    public init(track: Track, jpegArtwork: [UInt8]?) {
        func filled(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }
        title = track.title
        artist = track.artist
        album = filled(track.album)
        albumArtist = filled(track.albumArtist)
        genre = filled(track.genre)
        date = filled(track.releaseDate)
        composer = filled(track.composer)
        trackNumber = track.trackNumber
        trackCount = track.trackCount
        discNumber = track.discNumber
        discCount = track.discCount
        self.jpegArtwork = jpegArtwork
    }

    var year: String? { date.map { String($0.prefix(4)) } }

    static func fraction(_ n: Int?, _ total: Int?) -> String? {
        n.map { n in total.map { "\(n)/\($0)" } ?? "\(n)" }
    }
}

enum ID3 {
    struct Frame { var id: String; var flags: [UInt8]; var body: [UInt8] }

    static func leadingTagLength(_ b: [UInt8]) -> Int {
        guard b.count >= 10, b.code(0, 3) == "ID3" else { return 0 }
        return 10 + b.syncsafe(6) + (b[3] == 4 && b[5] & 0x10 != 0 ? 10 : 0)
    }

    /// Reprend les cadres existants (BPM, tonalité, points de repère…) et remplace ceux que l'app gère.
    static func rebuild(existing: [UInt8], values: TagValues, padding: Int, newVersion: Int = 3) -> [UInt8] {
        let version = parse(existing).isEmpty ? newVersion : existing[3] == 4 ? 4 : 3
        var frames = parse(existing)
        var replaced: Set<String> = []
        var added: [Frame] = []
        func text(_ id: String, _ value: String?) {
            guard let value else { return }
            replaced.insert(id)
            added.append(Frame(id: id, flags: [0, 0], body: [1, 0xFF, 0xFE] + value.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } + [0, 0]))
        }
        text("TIT2", values.title)
        text("TPE1", values.artist)
        text("TALB", values.album)
        text("TPE2", values.albumArtist)
        text("TCON", values.genre)
        text("TCOM", values.composer)
        text("TRCK", TagValues.fraction(values.trackNumber, values.trackCount))
        text("TPOS", TagValues.fraction(values.discNumber, values.discCount))
        if values.date != nil {
            replaced.formUnion(["TYER", "TDAT", "TIME", "TDRC"])
            text(version == 4 ? "TDRC" : "TYER", version == 4 ? values.date : values.year)
        }
        if let jpeg = values.jpegArtwork {
            replaced.insert("APIC")
            added.append(Frame(id: "APIC", flags: [0, 0], body: [0] + .code("image/jpeg") + [0, 3, 0] + jpeg))
        }
        frames.removeAll { replaced.contains($0.id) }
        var body: [UInt8] = []
        for frame in added + frames {
            body += .code(frame.id) + (version == 4 ? .syncsafe(frame.body.count) : .be32(frame.body.count)) + frame.flags + frame.body
        }
        body += [UInt8](repeating: 0, count: padding)
        return .code("ID3") + [UInt8(version), 0, 0] + .syncsafe(body.count) + body
    }

    /// Lit les cadres ID3v2.3 et v2.4. Une v2.2, obsolète, est abandonnée et remplacée.
    static func parse(_ b: [UInt8]) -> [Frame] {
        guard b.count >= 10, b.code(0, 3) == "ID3", b[3] == 3 || b[3] == 4 else { return [] }
        let version = b[3]
        var data = Array(b[10..<min(b.count, 10 + b.syncsafe(6))])
        if b[5] & 0x80 != 0, version == 3 { data = removeUnsync(data) }
        var i = 0
        if b[5] & 0x40 != 0, data.count >= 4 { i = version == 4 ? data.syncsafe(0) : data.be32(0) + 4 }
        var frames: [Frame] = []
        while i >= 0, i + 10 <= data.count, data[i] != 0 {
            let id = data.code(i)
            guard isFrameID(id) else { break }
            var size = version == 4 ? data.syncsafe(i + 4) : data.be32(i + 4)
            if version == 4 {
                // D'anciens iTunes écrivaient des tailles ordinaires en v2.4 : on garde la lecture qui tombe sur un cadre.
                let plain = data.be32(i + 4)
                if plain != size, !startsFrame(data, i + 10 + size), startsFrame(data, i + 10 + plain) { size = plain }
            }
            guard size >= 0, i + 10 + size <= data.count else { break }
            // Vieux iTunes : identifiant v2.2 complété par un blanc, invalide ici. On le saute, sans perdre la suite.
            if size > 0, id.last != " ", id.last != "\0" {
                frames.append(Frame(id: id, flags: Array(data[i + 8..<i + 10]), body: Array(data[i + 10..<i + 10 + size])))
            }
            i += 10 + size
        }
        return frames
    }

    private static func startsFrame(_ d: [UInt8], _ i: Int) -> Bool {
        if i == d.count { return true }
        guard i >= 0, i + 10 <= d.count else { return false }
        return d[i] == 0 || isFrameID(d.code(i))
    }

    private static func isFrameID(_ id: String) -> Bool {
        func valid(_ c: Character) -> Bool { c.isASCII && (c.isUppercase || c.isNumber) }
        return id.count == 4 && id.prefix(3).allSatisfy(valid) && (valid(id.last!) || id.last == " " || id.last == "\0")
    }

    private static func removeUnsync(_ d: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(d.count)
        var i = 0
        while i < d.count {
            out.append(d[i])
            if d[i] == 0xFF, i + 1 < d.count, d[i + 1] == 0 { i += 1 }
            i += 1
        }
        return out
    }
}
