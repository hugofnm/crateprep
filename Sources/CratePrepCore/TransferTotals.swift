import Foundation

/// Octets échangés sur Soulseek depuis le premier démarrage de slskd.
public struct TransferTotals: Equatable, Sendable {
    public var downloaded: Int64 = 0
    public var uploaded: Int64 = 0

    public init(downloaded: Int64 = 0, uploaded: Int64 = 0) {
        self.downloaded = downloaded
        self.uploaded = uploaded
    }

    /// Lit l'historique de slskd, même à l'arrêt. Son API, elle, compte en entier les fichiers interrompus.
    public init(slskdHistory url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let rows = try EncryptedDatabase(url, key: nil).rows("SELECT Direction, SUM(BytesTransferred) AS Bytes FROM Transfers GROUP BY Direction")
        for row in rows {
            let bytes = row["Bytes"].flatMap { Int64($0) } ?? 0
            switch row["Direction"] {
            case "Download": downloaded = bytes
            case "Upload": uploaded = bytes
            default: break
            }
        }
    }

    /// Envoyé divisé par téléchargé, `nil` tant que rien n'a été téléchargé.
    public var ratio: Double? { downloaded > 0 ? Double(uploaded) / Double(downloaded) : nil }
}
