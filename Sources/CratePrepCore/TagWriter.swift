import Foundation

public enum TagWriter {
    /// Renvoie le contenu du fichier avec ses nouvelles métadonnées. Le son n'est jamais réencodé.
    public static func tagged(_ bytes: [UInt8], values: TagValues) throws -> (bytes: [UInt8], format: AudioFormat) {
        guard let format = AudioFormat.detect(bytes) else { throw TagError.unsupported }
        let result = switch format {
        case .mp3: try mp3(bytes, values)
        case .flac: try flac(bytes, values)
        case .m4a: try MP4.tagged(bytes, values)
        case .aiff: try chunked(bytes, values, littleEndian: false)
        case .wav: try chunked(bytes, values, littleEndian: true)
        }
        return (result, format)
    }

    private static func mp3(_ b: [UInt8], _ values: TagValues) throws -> [UInt8] {
        let start = ID3.leadingTagLength(b)
        guard start < b.count else { throw TagError.incomplete }
        var end = b.count
        // Un vieux tag ID3v1 en fin de fichier contredirait les nouvelles valeurs.
        if end - start > 128, b.code(end - 128, 3) == "TAG" { end -= 128 }
        return ID3.rebuild(existing: Array(b[0..<start]), values: values, padding: 1024) + b[start..<end]
    }

    // MARK: - AIFF et WAV

    private static func chunked(_ b: [UInt8], _ values: TagValues, littleEndian: Bool) throws -> [UInt8] {
        let audioID = littleEndian ? "data" : "SSND"
        var out = Array(b[0..<12])
        out.reserveCapacity(b.count + 1_000_000)
        var existing: [UInt8] = []
        var hasAudio = false
        var i = 12
        while i + 8 <= b.count {
            let id = b.code(i)
            var size = littleEndian ? b.le32(i + 4) : b.be32(i + 4)
            // WAV écrit en flux : la taille du son n'a jamais été renseignée.
            if littleEndian, id == audioID, size == 0xFFFF_FFFF { size = b.count - i - 8 }
            guard i + 8 + size <= b.count else {
                if hasAudio { break } // Résidu après le son : sans importance.
                throw TagError.incomplete
            }
            let body = i + 8..<i + 8 + size
            if id == audioID { hasAudio = true }
            if id.uppercased() == "ID3 " {
                existing = Array(b[body])
            } else if littleEndian, id == "fmt ", let simple = plainFormat(b[body]) {
                out += .code("fmt ") + .le32(simple.count) + simple
            } else if !["NAME", "AUTH", "FLLR"].contains(id), !(id == "LIST" && b.code(i + 8) == "INFO") {
                out += b[i..<i + 4] + (littleEndian ? .le32(size) : .be32(size)) + b[body]
                if size % 2 == 1 { out.append(0) }
            }
            i = body.upperBound + size % 2
        }
        guard hasAudio else { throw TagError.incomplete }
        var tag = ID3.rebuild(existing: existing, values: values, padding: 0, newVersion: littleEndian ? 3 : 4)
        let size = tag.count
        if size % 2 == 1 { tag.append(0) }
        out += .code(littleEndian ? "id3 " : "ID3 ") + (littleEndian ? .le32(size) : .be32(size)) + tag
        guard out.count - 8 <= 0xFFFF_FFFF else { throw TagError.unsupported }
        out.replaceSubrange(4..<8, with: littleEndian ? [UInt8].le32(out.count - 8) : [UInt8].be32(out.count - 8))
        return out
    }

    /// Des platines refusent l'en-tête « extensible », inutile en mono ou stéréo : on le ramène à la forme courante.
    private static func plainFormat(_ body: ArraySlice<UInt8>) -> [UInt8]? {
        let b = Array(body)
        guard b.count >= 40, b[0] == 0xFE, b[1] == 0xFF, b[2] <= 2, b[3] == 0, b[24] == 1, b[25] == 0 else { return nil }
        // Moins de bits utiles que la taille des échantillons : l'en-tête complet reste nécessaire.
        guard b[14] == b[18], b[15] == b[19] else { return nil }
        return [1, 0] + b[2..<16]
    }

    // MARK: - FLAC

    private static func flac(_ b: [UInt8], _ values: TagValues) throws -> [UInt8] {
        var i = ID3.leadingTagLength(b)
        guard b.code(i) == "fLaC" else { throw TagError.unsupported }
        i += 4
        var kept: [(type: UInt8, body: [UInt8])] = []
        var vendor: [UInt8] = .code("CratePrep")
        var comments: [[UInt8]] = []
        var last = false
        while !last {
            guard i + 4 <= b.count else { throw TagError.incomplete }
            last = b[i] & 0x80 != 0
            let type = b[i] & 0x7F, size = b.be24(i + 1)
            guard i + 4 + size <= b.count else { throw TagError.incomplete }
            let body = Array(b[i + 4..<i + 4 + size])
            i += 4 + size
            switch type {
            case 1: break // Remplissage, recréé plus bas.
            case 4: (vendor, comments) = parseComments(body) ?? (vendor, comments)
            case 6 where values.jpegArtwork != nil && body.count >= 4 && [0, 3].contains(body.be32(0)): break
            default: kept.append((type, body))
            }
        }
        guard kept.first?.type == 0, i < b.count else { throw TagError.incomplete }

        var added: [(String, String)] = []
        func set(_ key: String, _ value: String?) { if let value { added.append((key, value)) } }
        set("TITLE", values.title)
        set("ARTIST", values.artist)
        set("ALBUM", values.album)
        set("ALBUMARTIST", values.albumArtist)
        set("GENRE", values.genre)
        set("DATE", values.date)
        set("COMPOSER", values.composer)
        set("TRACKNUMBER", values.trackNumber.map(String.init))
        set("TRACKTOTAL", values.trackCount.map(String.init))
        set("DISCNUMBER", values.discNumber.map(String.init))
        set("DISCTOTAL", values.discCount.map(String.init))
        var replaced = Set(added.map(\.0))
        if replaced.contains("DATE") { replaced.insert("YEAR") }
        if replaced.contains("TRACKTOTAL") { replaced.insert("TOTALTRACKS") }
        if replaced.contains("DISCTOTAL") { replaced.insert("TOTALDISCS") }
        if values.jpegArtwork != nil { replaced.insert("METADATA_BLOCK_PICTURE") }
        comments.removeAll { comment in
            let key = String(decoding: comment.prefix { $0 != UInt8(ascii: "=") }, as: UTF8.self).uppercased()
            return replaced.contains(key)
        }
        comments = added.map { Array("\($0.0)=\($0.1)".utf8) } + comments
        var body = [UInt8].le32(vendor.count) + vendor + [UInt8].le32(comments.count)
        for comment in comments { body += .le32(comment.count) + comment }
        kept.append((4, body))
        if let jpeg = values.jpegArtwork {
            let mime = [UInt8].code("image/jpeg")
            let size = jpegSize(jpeg)
            kept.append((6, .be32(3) + .be32(mime.count) + mime + .be32(0) + .be32(size.width) + .be32(size.height)
                + .be32(24) + .be32(0) + .be32(jpeg.count) + jpeg))
        }
        kept.append((1, [UInt8](repeating: 0, count: 4096)))

        var out = [UInt8].code("fLaC")
        for (index, block) in kept.enumerated() {
            guard block.body.count <= 0xFF_FFFF else { throw TagError.unsupported }
            out += [block.type | (index == kept.count - 1 ? 0x80 : 0)] + .be24(block.body.count) + block.body
        }
        return out + b[i...]
    }

    static func parseComments(_ b: [UInt8]) -> (vendor: [UInt8], comments: [[UInt8]])? {
        guard b.count >= 8 else { return nil }
        var i = 4 + b.le32(0)
        guard i + 4 <= b.count else { return nil }
        let vendor = Array(b[4..<i])
        let count = b.le32(i)
        i += 4
        var comments: [[UInt8]] = []
        for _ in 0..<count {
            guard i + 4 <= b.count else { break }
            let size = b.le32(i)
            guard i + 4 + size <= b.count else { break }
            comments.append(Array(b[i + 4..<i + 4 + size]))
            i += 4 + size
        }
        return (vendor, comments)
    }

    static func jpegSize(_ b: [UInt8]) -> (width: Int, height: Int) {
        var i = 2
        while i + 9 <= b.count, b[i] == 0xFF {
            let marker = b[i + 1]
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                return (b.be16(i + 7), b.be16(i + 5))
            }
            i += 2 + b.be16(i + 2)
        }
        return (0, 0)
    }
}

/// Réécriture des métadonnées iTunes d'un fichier MP4 (AAC ou ALAC).
enum MP4 {
    struct Box { var type: String; var header: Int; var range: Range<Int> }

    static func boxes(_ b: [UInt8], _ range: Range<Int>) throws -> [Box] {
        var result: [Box] = []
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            var size = b.be32(i), header = 8
            if size == 1 {
                guard i + 16 <= range.upperBound else { throw TagError.incomplete }
                size = b.be64(i + 8)
                header = 16
            } else if size == 0 {
                size = range.upperBound - i
            }
            guard size >= header, size <= range.upperBound - i else { throw TagError.incomplete }
            result.append(Box(type: b.code(i + 4), header: header, range: i..<i + size))
            i += size
        }
        return result
    }

    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] { .be32(body.count + 8) + .code(type) + body }

    static func tagged(_ b: [UInt8], _ values: TagValues) throws -> [UInt8] {
        let top = try boxes(b, 0..<b.count)
        guard !top.contains(where: { $0.type == "moof" }) else { throw TagError.unsupported }
        guard let moov = top.first(where: { $0.type == "moov" }), top.contains(where: { $0.type == "mdat" }) else {
            throw TagError.incomplete
        }
        // Les entrées audio protégées par FairPlay portent le type « drms ».
        let moovBytes = Array(b[moov.range])
        if Data(moovBytes).range(of: Data("drms".utf8)) != nil { throw TagError.protected }

        // Première passe pour connaître la nouvelle taille, seconde pour corriger les adresses du son.
        let draft = try rebuildMoov(b, moov, values, shift: 0)
        let delta = draft.count - moov.range.count
        let final = try rebuildMoov(b, moov, values, shift: delta)
        return b[..<moov.range.lowerBound] + final + b[moov.range.upperBound...]
    }

    private static func rebuildMoov(_ b: [UInt8], _ moov: Box, _ values: TagValues, shift: Int) throws -> [UInt8] {
        var body: [UInt8] = []
        var userData: [UInt8] = []
        var items: [UInt8] = []
        for child in try boxes(b, moov.range.lowerBound + moov.header..<moov.range.upperBound) {
            if child.type == "udta" {
                // Certains fichiers terminent « udta » par quatre octets nuls, ignorés ici.
                for entry in (try? boxes(b, child.range.lowerBound + child.header..<child.range.upperBound)) ?? [] {
                    if entry.type == "meta" { items = (try? keptItems(b, entry, values)) ?? [] } else { userData += b[entry.range] }
                }
            } else {
                body += try patchOffsets(b, child, after: moov.range.lowerBound, shift: shift)
            }
        }
        let handler = box("hdlr", [0, 0, 0, 0, 0, 0, 0, 0] + .code("mdirappl") + [UInt8](repeating: 0, count: 9))
        let meta = box("meta", [0, 0, 0, 0] + handler + box("ilst", newItems(values) + items))
        return box("moov", body + box("udta", userData + meta))
    }

    private static func keptItems(_ b: [UInt8], _ meta: Box, _ values: TagValues) throws -> [UInt8] {
        var start = meta.range.lowerBound + meta.header
        if b.code(start + 4) != "hdlr" { start += 4 }
        guard start <= meta.range.upperBound else { return [] }
        guard let list = try boxes(b, start..<meta.range.upperBound).first(where: { $0.type == "ilst" }) else { return [] }
        var replaced: Set<String> = ["©nam", "©ART"]
        if values.album != nil { replaced.insert("©alb") }
        if values.albumArtist != nil { replaced.insert("aART") }
        if values.genre != nil { replaced.formUnion(["©gen", "gnre"]) }
        if values.date != nil { replaced.insert("©day") }
        if values.composer != nil { replaced.insert("©wrt") }
        if values.trackNumber != nil { replaced.insert("trkn") }
        if values.discNumber != nil { replaced.insert("disk") }
        if values.jpegArtwork != nil { replaced.insert("covr") }
        return try boxes(b, list.range.lowerBound + list.header..<list.range.upperBound)
            .filter { !replaced.contains($0.type) }.flatMap { b[$0.range] }
    }

    private static func newItems(_ values: TagValues) -> [UInt8] {
        var out: [UInt8] = []
        func item(_ type: String, _ kind: Int, _ body: [UInt8]) { out += box(type, box("data", .be32(kind) + .be32(0) + body)) }
        func text(_ type: String, _ value: String?) { if let value { item(type, 1, Array(value.utf8)) } }
        text("©nam", values.title)
        text("©ART", values.artist)
        text("©alb", values.album)
        text("aART", values.albumArtist)
        text("©gen", values.genre)
        text("©day", values.date)
        text("©wrt", values.composer)
        if let n = values.trackNumber { item("trkn", 0, [0, 0] + .be16(n) + .be16(values.trackCount ?? 0) + [0, 0]) }
        if let n = values.discNumber { item("disk", 0, [0, 0] + .be16(n) + .be16(values.discCount ?? 0)) }
        if let jpeg = values.jpegArtwork { item("covr", 13, jpeg) }
        return out
    }

    /// Décale les adresses des blocs audio situés après « moov », dont la taille vient de changer.
    private static func patchOffsets(_ b: [UInt8], _ source: Box, after limit: Int, shift: Int) throws -> [UInt8] {
        let start = source.range.lowerBound + source.header
        switch source.type {
        case "trak", "mdia", "minf", "stbl":
            var body: [UInt8] = []
            for child in try boxes(b, start..<source.range.upperBound) { body += try patchOffsets(b, child, after: limit, shift: shift) }
            return box(source.type, body)
        case "stco", "co64":
            let width = source.type == "stco" ? 4 : 8
            guard start + 8 <= source.range.upperBound else { throw TagError.incomplete }
            let count = b.be32(start + 4)
            guard start + 8 + count * width <= source.range.upperBound else { throw TagError.incomplete }
            var body = Array(b[start..<start + 8])
            for index in 0..<count {
                let position = start + 8 + index * width
                var offset = width == 4 ? b.be32(position) : b.be64(position)
                if offset > limit { offset += shift }
                body += width == 4 ? .be32(offset) : .be64(offset)
            }
            return box(source.type, body)
        default:
            return Array(b[source.range])
        }
    }
}
