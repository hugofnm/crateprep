import Foundation

public enum MirrorError: LocalizedError {
    case unreadable, notEnoughSpace(Int64)

    public var errorDescription: String? {
        switch self {
        case .unreadable: L("The content to copy could not be read in full.")
        case .notEnoughSpace(let bytes): L("\(bytes.formatted(.byteCount(style: .file))) more is needed at the destination.")
        }
    }
}

public struct MirrorResult: Sendable, Equatable {
    public var copied = 0
    public var bytes: Int64 = 0
    /// Files that disappeared from the drive, set aside in the backup.
    public var retired = 0
    /// Too many disappearances to be followed without confirmation.
    public var suspicious = 0
    /// Files modified during the copy, picked up again next time.
    public var postponed = 0
}

/// Copies a drive to a folder, in one direction only. Nothing is ever deleted from the backup:
/// what disappeared from the drive, or got in the way of the copy, goes to "Removed files".
public enum FolderMirror {
    public static let retiredFolder = "Removed files"
    /// Its name in versions of the app that were only in French.
    private static let formerRetiredFolder = "Fichiers retirés"

    struct Record: Codable, Equatable {
        var size: Int64
        var modified: Date
    }

    private static let ignored: Set<String> = [".DS_Store", ".Trashes", ".Trash", ".Spotlight-V100", ".fseventsd", ".TemporaryItems",
                                               ".DocumentRevisions-V100", ".apdisk", "System Volume Information", "$RECYCLE.BIN", retiredFolder, formerRetiredFolder]

    /// `manifest` remembers what was copied: this is what tells our files from those that were already there.
    public static func sync(from source: URL, to target: URL, manifest: URL, allowsMassRemoval: Bool = false,
                            progress: (_ fraction: Double, _ name: String) -> Void = { _, _ in }) throws -> MirrorResult {
        let manager = FileManager.default
        var records = (try? JSONDecoder().decode([String: Record].self, from: Data(contentsOf: manifest))) ?? [:]
        func save() {
            try? manager.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(records).write(to: manifest, options: .atomic)
        }
        defer { save() }

        let files = try list(source)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        _ = LegacyFolder.moved(retiredFolder, formerly: formerRetiredFolder, in: target)
        for folder in Set(files.keys.map { ($0 as NSString).deletingLastPathComponent }) {
            let url = folder.isEmpty ? target : target.appendingPathComponent(folder)
            for name in (try? manager.contentsOfDirectory(atPath: url.path)) ?? [] where name.hasPrefix(".crateprep-") && name.hasSuffix(".tmp") {
                try? manager.removeItem(at: url.appendingPathComponent(name))
            }
        }

        var result = MirrorResult()
        var toCopy: [(path: String, record: Record)] = []
        for (path, record) in files {
            let there = size(of: target.appendingPathComponent(path))
            if records[path] == record, there == record.size { continue }
            // Copied by hand, lost register, or a mere date change (daylight saving time on FAT32): no need to start over.
            if there == record.size,
               manager.contentsEqual(atPath: source.appendingPathComponent(path).path, andPath: target.appendingPathComponent(path).path) {
                records[path] = record
                continue
            }
            toCopy.append((path, record))
        }
        toCopy.sort { $0.path < $1.path }
        let total = toCopy.reduce(0) { $0 + $1.record.size }
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        let reclaimed = toCopy.reduce(Int64(0)) { sum, file in
            let old = size(of: target.appendingPathComponent(file.path))
            return old != nil && old == records[file.path]?.size ? sum + old! : sum
        }
        // The copy precedes the deletion of the old file: there must be room for both.
        let needed = max(0, total - reclaimed) + (toCopy.map(\.record.size).max() ?? 0) + 20_000_000
        if let free = (try? target.resourceValues(forKeys: keys))?.volumeAvailableCapacity, free > 0, Int64(free) < needed {
            throw MirrorError.notEnoughSpace(needed - Int64(free))
        }

        var done: Int64 = 0
        for (index, (path, record)) in toCopy.enumerated() {
            try Task.checkCancellation()
            progress(total > 0 ? Double(done) / Double(total) : 0, (path as NSString).lastPathComponent)
            let from = source.appendingPathComponent(path), to = target.appendingPathComponent(path)
            let partial = to.deletingLastPathComponent().appendingPathComponent(".crateprep-\(UUID().uuidString.prefix(8)).tmp")
            do {
                try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                let written = try copy(from, to: partial) { progress(Double(done + $0) / Double(max(total, 1)), (path as NSString).lastPathComponent) }
                // rekordbox or the app may have written during the read.
                guard written == record.size, self.record(of: from) == record else {
                    try? manager.removeItem(at: partial)
                    result.postponed += 1
                    continue
                }
                if let old = size(of: to) {
                    if records[path]?.size == old { try manager.removeItem(at: to) } else { try retire(path, in: target) }
                }
                try manager.moveItem(at: partial, to: to)
                try? manager.setAttributes([.modificationDate: record.modified], ofItemAtPath: to.path)
                Filer.removeSidecars(of: [partial, to])
            } catch {
                try? manager.removeItem(at: partial)
                throw error
            }
            records[path] = record
            result.copied += 1
            result.bytes += record.size
            done += record.size
            if index % 20 == 19 { save() }
        }

        guard manager.fileExists(atPath: source.path) else { throw MirrorError.unreadable }
        let gone = records.keys.filter { files[$0] == nil }.sorted()
        // An emptied or damaged drive must not empty the backup too.
        if !allowsMassRemoval, gone.count > max(20, records.count / 5) {
            result.suspicious = gone.count
        } else {
            for path in gone {
                try Task.checkCancellation()
                if size(of: target.appendingPathComponent(path)) == records[path]?.size {
                    try retire(path, in: target)
                    result.retired += 1
                }
                records[path] = nil
            }
        }
        progress(1, "")
        return result
    }

    private static func list(_ root: URL) throws -> [String: Record] {
        var failure = false
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let base = root.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: base.path),
              let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: keys, errorHandler: { url, _ in
                  // Some system folders of the drive are always off limits.
                  if !ignored.contains(url.lastPathComponent) { failure = true }
                  return true
              }) else { throw MirrorError.unreadable }
        let prefix = base.path == "/" ? "/" : base.path + "/"
        var result: [String: Record] = [:]
        for case let url as URL in walker {
            let name = url.lastPathComponent
            if ignored.contains(name) { walker.skipDescendants(); continue }
            if name.hasPrefix("._") || (name.hasPrefix(".crateprep-") && name.hasSuffix(".tmp")) { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { failure = true; continue }
            guard values.isRegularFile == true else { continue }
            let path = url.path.hasPrefix(prefix) ? url.path : url.resolvingSymlinksInPath().path
            guard path.hasPrefix(prefix) else { failure = true; continue }
            result[String(path.dropFirst(prefix.count))] = Record(size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast)
        }
        if failure { throw MirrorError.unreadable }
        return result
    }

    private static func record(of url: URL) -> Record? {
        // A new URL object keeps no cached value.
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
        return Record(size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast)
    }

    private static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }

    private static func copy(_ source: URL, to target: URL, progress: (Int64) -> Void) throws -> Int64 {
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: target)
        defer { try? input.close(); try? output.close() }
        var written: Int64 = 0
        while true {
            try Task.checkCancellation()
            let count = try autoreleasepool { () -> Int in
                guard let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty else { return 0 }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            if count == 0 { break }
            written += Int64(count)
            progress(written)
        }
        if fcntl(output.fileDescriptor, F_FULLFSYNC) == -1 { try? output.synchronize() }
        return written
    }

    private static func retire(_ path: String, in target: URL) throws {
        let manager = FileManager.default
        let folder = target.appendingPathComponent(retiredFolder), wanted = folder.appendingPathComponent(path)
        try manager.createDirectory(at: wanted.deletingLastPathComponent(), withIntermediateDirectories: true)
        var url = wanted, number = 2
        while manager.fileExists(atPath: url.path) {
            url = wanted.deletingPathExtension().appendingPathExtension("\(number)" + (wanted.pathExtension.isEmpty ? "" : ".\(wanted.pathExtension)"))
            number += 1
        }
        try manager.moveItem(at: target.appendingPathComponent(path), to: url)
    }
}
