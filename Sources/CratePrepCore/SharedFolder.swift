import Foundation

/// Un dossier public sur Soulseek. slskd refuse de démarrer si deux dossiers partagés portent le même nom.
public struct SharedFolder: Hashable, Sendable {
    /// Nom montré aux autres utilisateurs, à la place du chemin.
    public var alias: String
    public var path: String

    /// Écriture attendue par slskd. Il coupe au dernier « ] » : un chemin qui en contient ne peut pas recevoir de nom.
    public var entry: String { Self.canBeNamed(path) ? "[\(alias)]\(path)" : path }

    private static func canBeNamed(_ path: String) -> Bool { !path.contains("]") }

    public func isInside(_ folder: String) -> Bool { Self.contains(folder, path) }

    /// Nomme chaque dossier. Un dossier placé dans un autre est déjà partagé avec lui.
    public static func list(_ paths: [String]) -> [SharedFolder] {
        var kept: [String] = []
        for path in paths where !path.isEmpty && !kept.contains(path) { kept.append(path) }
        kept = kept.filter { path in !kept.contains { $0 != path && contains($0, path) } }
        // Ceux qu'on ne peut pas nommer gardent leur nom de dossier : les autres s'y adaptent, un deuxième identique est laissé de côté.
        var names: Set<String> = []
        kept = kept.filter { canBeNamed($0) || names.insert(($0 as NSString).lastPathComponent.lowercased()).inserted }
        return kept.map { path in
            let base = (path as NSString).lastPathComponent.replacingOccurrences(of: "[", with: "_").replacingOccurrences(of: "\\", with: "_")
            guard canBeNamed(path) else { return SharedFolder(alias: (path as NSString).lastPathComponent, path: path) }
            var alias = base, number = 2
            while !names.insert(alias.lowercased()).inserted {
                alias = "\(base) \(number)"
                number += 1
            }
            return SharedFolder(alias: alias, path: path)
        }
    }

    private static func contains(_ folder: String, _ path: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
