import Foundation

public enum KeyDiskError: LocalizedError {
    case notErasable, changed, failed(String), notRenamed(String)

    public var errorDescription: String? {
        switch self {
        case .notErasable: L("This disk cannot be formatted from CratePrep.")
        case .changed: L("This is no longer the same drive. Nothing was erased.")
        case .notRenamed(let message): L("The name could not be changed. \(message)")
        case .failed(let message): L("Formatting failed. \(message)")
        }
    }
}

/// The physical disk behind a volume.
public struct KeyDisk: Hashable, Sendable {
    /// `disk4`
    public var identifier: String
    public var size: Int64
    /// "MS-DOS FAT32", "ExFAT", "APFS"…
    public var fileSystem: String
    public var usesMBR: Bool
    public var isFAT32: Bool
    /// All the volumes of the disk: they would be erased together.
    public var volumes: [String]
    public var isErasable: Bool
    var volumeUUID: String?

    /// Readable by every player.
    public var isCompatible: Bool { isFAT32 && usesMBR }

    /// What is known about the disk of a volume, `nil` if it has disappeared.
    public init?(volume: URL) {
        guard let info = Self.info(volume.path), var whole = info["ParentWholeDisk"] as? String else { return nil }
        // An APFS volume lives in a virtual disk: the real one is that of its container.
        if let store = (info["APFSPhysicalStores"] as? [[String: Any]])?.first?["APFSPhysicalStore"] as? String {
            guard let physical = Self.info(store)?["ParentWholeDisk"] as? String else { return nil }
            whole = physical
        }
        guard let disk = Self.info(whole) else { return nil }
        identifier = whole
        size = (disk["TotalSize"] as? NSNumber)?.int64Value ?? 0
        fileSystem = info["FilesystemName"] as? String ?? info["FilesystemType"] as? String ?? L("Unknown format")
        isFAT32 = (info["FilesystemName"] as? String)?.contains("FAT32") == true
        usesMBR = disk["Content"] as? String == "FDisk_partition_scheme"
        volumeUUID = info["VolumeUUID"] as? String
        volumes = Self.volumeNames(on: whole)
        func flag(_ key: String) -> Bool? { (disk[key] as? NSNumber)?.boolValue }
        let system = Self.info("/")
        let systemDisks = [system?["ParentWholeDisk"] as? String]
            + ((system?["APFSPhysicalStores"] as? [[String: Any]]) ?? []).map { ($0["APFSPhysicalStore"] as? String).flatMap { Self.info($0)?["ParentWholeDisk"] as? String } }
        // FAT32 stops at 2 TB with this partition table.
        isErasable = flag("Internal") == false && flag("WritableMedia") == true && flag("RemovableMediaOrExternalDevice") == true
            && !systemDisks.contains(whole) && size > 64_000_000 && size <= 2_199_023_255_552
    }

    /// Erases the whole disk and creates a single FAT32 volume on it, with the partition table that players read. Returns the new volume.
    /// - `volume`: where it is mounted; it is read again just before, so as never to erase a disk plugged in meanwhile.
    public func erase(volume: URL, named name: String) throws -> URL {
        guard let now = KeyDisk(volume: volume), now == self else { throw KeyDiskError.changed }
        guard isErasable else { throw KeyDiskError.notErasable }
        let label = Self.label(name)
        guard !label.isEmpty else { throw KeyDiskError.failed(L("The name is empty.")) }
        let (status, output) = try Self.run(["eraseDisk", "MS-DOS FAT32", label, "MBRFormat", identifier])
        guard status == 0 else {
            let reason = String(decoding: output, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
            throw KeyDiskError.failed(reason)
        }
        for _ in 0..<40 {
            if let path = Self.partitions(on: identifier).compactMap({ $0["MountPoint"] as? String }).first(where: { $0.hasPrefix("/Volumes/") }) {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw KeyDiskError.failed(L("The drive is formatted, but macOS did not mount it again. Unplug it, then plug it back in."))
    }

    /// Changes the name of the volume without touching the files. Returns where it is mounted afterwards.
    public func rename(volume: URL, to name: String) throws -> URL {
        guard let now = KeyDisk(volume: volume), now == self else { throw KeyDiskError.changed }
        let new = self.name(for: name)
        guard !new.isEmpty else { throw KeyDiskError.notRenamed(L("The name is empty.")) }
        let (status, output) = try Self.run(["rename", volume.path, new])
        guard status == 0 else {
            throw KeyDiskError.notRenamed(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        for _ in 0..<20 {
            if let part = Self.partitions(on: identifier).first(where: { $0["VolumeName"] as? String == new }), let path = part["MountPoint"] as? String {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return URL(fileURLWithPath: "/Volumes/\(new)", isDirectory: true)
    }

    /// The name as this disk can carry it.
    public func name(for name: String) -> String {
        fileSystem.hasPrefix("MS-DOS") ? Self.label(name) : FileNaming.sanitize(name, maxLength: fileSystem == "ExFAT" ? 11 : 60)
    }

    /// Name valid on FAT32: 11 characters at most, uppercase without accents.
    public static func label(_ name: String) -> String {
        let plain = name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US")).uppercased()
        let kept = plain.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || " -_".unicodeScalars.contains(scalar)) ? Character(scalar) : " "
        }
        let words = String(kept).split(separator: " ").joined(separator: " ")
        return String(words.prefix(11)).trimmingCharacters(in: CharacterSet(charactersIn: " -"))
    }

    private static func partitions(on disk: String) -> [[String: Any]] {
        guard let (status, output) = try? run(["list", "-plist", disk]), status == 0,
              let list = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any] else { return [] }
        return ((list["AllDisksAndPartitions"] as? [[String: Any]]) ?? []).flatMap { [$0] + (($0["Partitions"] as? [[String: Any]]) ?? []) }
    }

    private static func volumeNames(on disk: String) -> [String] {
        partitions(on: disk).filter { $0["Content"] as? String != "EFI" }.compactMap { part in
            if let name = part["VolumeName"] as? String, !name.isEmpty { return name }
            return part["DeviceIdentifier"] as? String == disk ? nil : part["Content"] as? String
        }
    }

    private static func info(_ target: String) -> [String: Any]? {
        guard let (status, output) = try? run(["info", "-plist", target]), status == 0 else { return nil }
        return try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any]
    }

    private static func run(_ arguments: [String]) throws -> (Int32, Data) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}

/// What takes up space on a drive.
public struct KeyUsage: Equatable, Sendable {
    public struct Part: Identifiable, Equatable, Sendable {
        public enum Kind: Hashable, Sendable { case playlist(String), otherMusic, rekordbox, trash, other }
        public var kind: Kind
        public var name: String
        public var bytes: Int64
        public var id: Kind { kind }
    }

    public var total: Int64
    public var free: Int64
    /// Without the empty categories.
    public var parts: [Part]

    /// `folders`: the folder of each playlist.
    public init?(volume: URL, folders: [(id: String, name: String, url: URL)]) {
        let root = URL(fileURLWithPath: Self.realPath(volume), isDirectory: true)
        guard let space = try? URL(fileURLWithPath: root.path).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = space.volumeTotalCapacity, let free = space.volumeAvailableCapacity else { return nil }
        self.total = Int64(total)
        self.free = Int64(free)
        // The most specific folder first, if one contains another.
        let places = folders.map { (id: $0.id, path: Self.realPath($0.url) + "/") }.sorted { $0.path.count > $1.path.count }
        var bytes: [Part.Kind: Int64] = [:]
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in true }) else { return nil }
        while let url = walker.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let path = url.path, inside = path.dropFirst(root.path.count + 1)
            let kind: Part.Kind = if inside.hasPrefix(".Trashes/") { .trash }
                else if let place = places.first(where: { path.hasPrefix($0.path) }) { .playlist(place.id) }
                else if inside.hasPrefix("PIONEER/") { .rekordbox }
                else if AudioFormat.knownExtensions.contains(url.pathExtension.lowercased()) { .otherMusic } else { .other }
            // On FAT32, macOS sometimes announces a zero allocated size.
            bytes[kind, default: 0] += Int64(max(values.totalFileAllocatedSize ?? 0, values.fileSize ?? 0))
        }
        // What the file system keeps for itself counts as "Other".
        bytes[.other] = nil
        let known: Int64 = bytes.values.reduce(0, +)
        bytes[.other] = max(0, self.total - self.free - known)
        var parts: [Part] = []
        var seen: Set<String> = []
        for folder in folders where seen.insert(folder.id).inserted {
            parts.append(Part(kind: .playlist(folder.id), name: folder.name, bytes: bytes[.playlist(folder.id)] ?? 0))
        }
        let common: [(Part.Kind, String)] = [(.otherMusic, L("Other music")), (.rekordbox, "rekordbox"), (.trash, L("Trash")), (.other, L("Other"))]
        for (kind, name) in common { parts.append(Part(kind: kind, name: name, bytes: bytes[kind] ?? 0)) }
        self.parts = parts.filter { $0.bytes > 0 }
    }

    /// The path as the enumeration returns it, without symbolic links.
    private static func realPath(_ url: URL) -> String {
        guard let path = realpath(url.path, nil) else { return url.path }
        defer { Darwin.free(path) }
        return String(cString: path)
    }
}
