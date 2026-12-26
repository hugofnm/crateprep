import Foundation

/// A destination folder, found by its volume identifier: the USB drive can be
/// unplugged, plugged back in or mounted under another name without losing the link.
public struct Destination: Codable, Hashable, Sendable {
    public var volumeUUID: String?
    public var volumeName: String
    public var volumePath: String
    public var relativePath: String

    public init?(folder: URL) {
        let folder = folder.standardizedFileURL
        // The folder may not exist yet: start from the first existing parent.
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

    /// Same volume, whatever the folder.
    public func isOnSameVolume(as other: Destination) -> Bool {
        volumeUUID != nil ? volumeUUID == other.volumeUUID : volumePath == other.volumePath
    }

    /// The same folder on another volume.
    public func moved(to other: Destination) -> Destination {
        var copy = other
        copy.relativePath = relativePath
        return copy
    }

    /// Same folder, even if the drive was renamed or mounted elsewhere.
    public func isSamePlace(as other: Destination) -> Bool {
        guard relativePath == other.relativePath else { return false }
        return volumeUUID != nil ? volumeUUID == other.volumeUUID : volumePath == other.volumePath
    }

    /// `nil` as long as the volume is not mounted.
    public func resolve() -> URL? {
        let keys: [URLResourceKey] = [.volumeUUIDStringKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        for volume in volumes {
            let uuid = (try? volume.resourceValues(forKeys: Set(keys)))?.volumeUUIDString
            let matches = volumeUUID != nil ? uuid == volumeUUID : volume.standardizedFileURL.path == volumePath
            // The system volume and its data volume can share an identifier: the path settles it.
            guard matches, volumePath != "/" || volume.path == "/" else { continue }
            return relativePath.isEmpty ? volume : volume.appendingPathComponent(relativePath, isDirectory: true)
        }
        return nil
    }

    /// The root of the volume, if it is mounted.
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
    /// Name valid on FAT32/exFAT and readable by players.
    public static func sanitize(_ name: String, maxLength: Int = 120) -> String {
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters).union(.illegalCharacters)
        var result = String(String.UnicodeScalarView(name.precomposedStringWithCanonicalMapping.unicodeScalars.map {
            forbidden.contains($0) ? "_" : $0
        }))
        // Invisible direction marks are format characters, classified as control characters.
        result = result.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        result = String(result.prefix(maxLength))
        let edges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "."))
        return result.trimmingCharacters(in: edges)
    }

    public static func fileName(for track: Track, extension ext: String) -> String {
        let base = sanitize("\(sanitize(track.artist, maxLength: 60)) - \(track.title)")
        return "\(base.isEmpty ? track.songID : base).\(ext)"
    }

    /// Suggested folder for a playlist. Players do not display emoji: they are removed.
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
