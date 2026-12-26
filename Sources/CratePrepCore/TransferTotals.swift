import Foundation

/// Bytes exchanged on Soulseek since slskd was first started.
public struct TransferTotals: Equatable, Sendable {
    public var downloaded: Int64 = 0
    public var uploaded: Int64 = 0

    public init(downloaded: Int64 = 0, uploaded: Int64 = 0) {
        self.downloaded = downloaded
        self.uploaded = uploaded
    }

    /// Reads the slskd history, even when it is stopped. Its API counts interrupted files in full.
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

    /// Sent divided by downloaded, `nil` as long as nothing has been downloaded.
    public var ratio: Double? { downloaded > 0 ? Double(uploaded) / Double(downloaded) : nil }
}
