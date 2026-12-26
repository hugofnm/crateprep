import Foundation

/// A drive to copy to a folder on the Mac, a network share or another drive.
public struct Backup: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString
    public var source: Destination
    public var target: Destination
    /// Address of the network share, to find it again or reconnect it.
    public var remoteURL: URL?
    public var isAutomatic = true
    public var lastSuccess: Date?

    public init(source: Destination, target: Destination, remoteURL: URL? = nil) {
        self.source = source
        self.target = target
        self.remoteURL = remoteURL
    }

    /// `nil` if the volume is not plugged in, or the share not connected.
    public func resolveTarget() -> URL? {
        guard let remoteURL else { return target.resolve() }
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        // A share can be mounted under a different name from one time to the next.
        let volume = volumes.first { (try? $0.resourceValues(forKeys: Set(keys)))?.volumeURLForRemounting == remoteURL }
        return volume.map { target.relativePath.isEmpty ? $0 : $0.appendingPathComponent(target.relativePath, isDirectory: true) }
    }

    /// The address to remember if this folder is on a network share.
    public static func remoteURL(of folder: URL) -> URL? {
        let values = try? folder.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLForRemountingKey])
        return values?.volumeIsLocal == false ? values?.volumeURLForRemounting : nil
    }

    /// A copy inside the drive, or the other way round, would copy itself.
    public static func overlap(_ first: URL, _ second: URL) -> Bool {
        let a = first.resolvingSymlinksInPath().path + "/", b = second.resolvingSymlinksInPath().path + "/"
        return a.hasPrefix(b) || b.hasPrefix(a)
    }
}
