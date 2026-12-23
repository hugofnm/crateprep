import Foundation

public enum AudioFormat: String, Sendable {
    case mp3, flac, m4a, aiff, wav

    public var fileExtension: String { rawValue }

    public static let knownExtensions: Set<String> = ["mp3", "flac", "m4a", "mp4", "aif", "aiff", "aifc", "wav", "wave"]
}

public enum TagError: LocalizedError {
    case unsupported, incomplete, protected

    public var errorDescription: String? {
        switch self {
        case .unsupported: "Format audio non pris en charge."
        case .incomplete: "Fichier incomplet ou abîmé."
        case .protected: "Fichier protégé par DRM : il ne sera pas lisible sur les platines."
        }
    }
}

extension Array where Element == UInt8 {
    func be16(_ i: Int) -> Int { Int(self[i]) << 8 | Int(self[i + 1]) }
    func be24(_ i: Int) -> Int { Int(self[i]) << 16 | be16(i + 1) }
    func be32(_ i: Int) -> Int { be16(i) << 16 | be16(i + 2) }
    func be64(_ i: Int) -> Int { Int(truncatingIfNeeded: UInt64(be32(i)) << 32 | UInt64(be32(i + 4))) }
    func le32(_ i: Int) -> Int { Int(self[i]) | Int(self[i + 1]) << 8 | Int(self[i + 2]) << 16 | Int(self[i + 3]) << 24 }
    func syncsafe(_ i: Int) -> Int { Int(self[i] & 0x7F) << 21 | Int(self[i + 1] & 0x7F) << 14 | Int(self[i + 2] & 0x7F) << 7 | Int(self[i + 3] & 0x7F) }
    /// Texte Latin-1, pour les identifiants de blocs.
    func code(_ i: Int, _ length: Int = 4) -> String {
        guard i >= 0, i + length <= count else { return "" }
        return String(String.UnicodeScalarView(self[i..<i + length].map { Unicode.Scalar($0) }))
    }

    static func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    static func be24(_ v: Int) -> [UInt8] { [UInt8(v >> 16 & 0xFF)] + be16(v) }
    static func be32(_ v: Int) -> [UInt8] { be16(v >> 16) + be16(v) }
    static func be64(_ v: Int) -> [UInt8] { be32(v >> 32) + be32(v) }
    static func le32(_ v: Int) -> [UInt8] { be32(v).reversed() }
    static func syncsafe(_ v: Int) -> [UInt8] { [UInt8(v >> 21 & 0x7F), UInt8(v >> 14 & 0x7F), UInt8(v >> 7 & 0x7F), UInt8(v & 0x7F)] }
    static func code(_ s: String) -> [UInt8] { s.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } }
}

extension AudioFormat {
    /// Reconnaît le format par le contenu : l'extension d'un fichier peut mentir.
    public static func detect(_ bytes: [UInt8]) -> AudioFormat? {
        guard bytes.count >= 16 else { return nil }
        switch bytes.code(0) {
        case "fLaC": return .flac
        case "RIFF" where bytes.code(8) == "WAVE": return .wav
        case "FORM" where ["AIFF", "AIFC"].contains(bytes.code(8)): return .aiff
        default: break
        }
        if bytes.code(4) == "ftyp" { return .m4a }
        if bytes.code(0, 3) == "ID3" {
            let end = ID3.leadingTagLength(bytes)
            return bytes.code(end) == "fLaC" ? .flac : .mp3
        }
        // Synchronisation MPEG ; une couche à 0 désignerait de l'AAC brut.
        if bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0, bytes[1] & 0x06 != 0 { return .mp3 }
        return nil
    }
}
