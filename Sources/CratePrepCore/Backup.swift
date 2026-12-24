import Foundation

/// Une clé à copier dans un dossier du Mac, un partage réseau ou une autre clé.
public struct Backup: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString
    public var source: Destination
    public var target: Destination
    /// Adresse du partage réseau, pour le retrouver ou le reconnecter.
    public var remoteURL: URL?
    public var isAutomatic = true
    public var lastSuccess: Date?

    public init(source: Destination, target: Destination, remoteURL: URL? = nil) {
        self.source = source
        self.target = target
        self.remoteURL = remoteURL
    }

    /// `nil` si le volume n'est pas branché, ou le partage pas connecté.
    public func resolveTarget() -> URL? {
        guard let remoteURL else { return target.resolve() }
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        // Un partage peut être monté sous un autre nom d'une fois à l'autre.
        let volume = volumes.first { (try? $0.resourceValues(forKeys: Set(keys)))?.volumeURLForRemounting == remoteURL }
        return volume.map { target.relativePath.isEmpty ? $0 : $0.appendingPathComponent(target.relativePath, isDirectory: true) }
    }

    /// L'adresse à retenir si ce dossier est sur un partage réseau.
    public static func remoteURL(of folder: URL) -> URL? {
        let values = try? folder.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLForRemountingKey])
        return values?.volumeIsLocal == false ? values?.volumeURLForRemounting : nil
    }

    /// Une copie à l'intérieur de la clé, ou l'inverse, se recopierait elle-même.
    public static func overlap(_ first: URL, _ second: URL) -> Bool {
        let a = first.resolvingSymlinksInPath().path + "/", b = second.resolvingSymlinksInPath().path + "/"
        return a.hasPrefix(b) || b.hasPrefix(a)
    }
}
