import Foundation

/// Un dossier de destination, retrouvé par l'identifiant du volume : la clé USB peut être
/// débranchée, rebranchée ou montée sous un autre nom sans perdre l'association.
public struct Destination: Codable, Hashable, Sendable {
    public var volumeUUID: String?
    public var volumeName: String
    public var volumePath: String
    public var relativePath: String

    public init?(folder: URL) {
        let folder = folder.standardizedFileURL
        // Le dossier peut ne pas exister encore : on part du premier parent existant.
        var probe = folder
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { return nil }
            probe = parent
        }
        guard let values = try? probe.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey, .volumeURLKey]),
              let volume = values.volume else { return nil }
        volumeUUID = values.volumeUUIDString
        volumeName = values.volumeName ?? volume.lastPathComponent
        volumePath = volume.standardizedFileURL.path
        let root = volumePath == "/" ? "" : volumePath
        guard folder.path == volumePath || folder.path.hasPrefix(root + "/") else { return nil }
        relativePath = String(folder.path.dropFirst(root.count)).trimmingCharacters(in: ["/"])
    }

    /// Même volume, quel que soit le dossier.
    public func isOnSameVolume(as other: Destination) -> Bool {
        volumeUUID != nil ? volumeUUID == other.volumeUUID : volumePath == other.volumePath
    }

    /// Le même dossier sur un autre volume.
    public func moved(to other: Destination) -> Destination {
        var copy = other
        copy.relativePath = relativePath
        return copy
    }

    /// Même dossier, même si la clé a été renommée ou montée ailleurs.
    public func isSamePlace(as other: Destination) -> Bool {
        guard relativePath == other.relativePath else { return false }
        return volumeUUID != nil ? volumeUUID == other.volumeUUID : volumePath == other.volumePath
    }

    /// `nil` tant que le volume n'est pas monté.
    public func resolve() -> URL? {
        let keys: [URLResourceKey] = [.volumeUUIDStringKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        for volume in volumes {
            let uuid = (try? volume.resourceValues(forKeys: Set(keys)))?.volumeUUIDString
            let matches = volumeUUID != nil ? uuid == volumeUUID : volume.standardizedFileURL.path == volumePath
            // Le volume système et son volume de données peuvent partager un identifiant : le chemin départage.
            guard matches, volumePath != "/" || volume.path == "/" else { continue }
            return relativePath.isEmpty ? volume : volume.appendingPathComponent(relativePath, isDirectory: true)
        }
        return nil
    }

    /// La racine du volume, s'il est monté.
    public func volumeRoot() -> URL? {
        var copy = self
        copy.relativePath = ""
        return copy.resolve()
    }

    public var displayPath: String {
        ([volumeName] + relativePath.split(separator: "/").map(String.init)).joined(separator: " › ")
    }
}

public enum FileNaming {
    /// Nom valide en FAT32/exFAT et lisible par les platines.
    public static func sanitize(_ name: String, maxLength: Int = 120) -> String {
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters).union(.illegalCharacters)
        var result = String(String.UnicodeScalarView(name.precomposedStringWithCanonicalMapping.unicodeScalars.map {
            forbidden.contains($0) ? "_" : $0
        }))
        // Les marques de direction invisibles sont des caractères de format, classés comme contrôles.
        result = result.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        result = String(result.prefix(maxLength))
        let edges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "."))
        return result.trimmingCharacters(in: edges)
    }

    public static func fileName(for track: Track, extension ext: String) -> String {
        let base = sanitize("\(sanitize(track.artist, maxLength: 60)) - \(track.title)")
        return "\(base.isEmpty ? track.songID : base).\(ext)"
    }

    /// Dossier proposé pour une playlist. Les platines n'affichent pas les emojis : ils sont retirés.
    public static func folderName(for playlistName: String, id: String) -> String {
        let kept = playlistName.unicodeScalars.filter {
            $0.properties.generalCategory != .format && !($0.properties.isEmojiPresentation || $0.value == 0xFE0F)
        }
        let name = sanitize(String(String.UnicodeScalarView(kept)), maxLength: 60)
        guard name.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return "Playlist \(id.suffix(5))"
        }
        return name
    }
}
