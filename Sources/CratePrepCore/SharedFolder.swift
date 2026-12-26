import Foundation

/// A public folder on Soulseek. slskd refuses to start if two shared folders have the same name.
public struct SharedFolder: Hashable, Sendable {
    /// Name shown to other users, instead of the path.
    public var alias: String
    public var path: String

    /// Notation expected by slskd. It cuts at the last "]": a path that contains one cannot be given a name.
    public var entry: String { Self.canBeNamed(path) ? "[\(alias)]\(path)" : path }

    private static func canBeNamed(_ path: String) -> Bool { !path.contains("]") }

    public func isInside(_ folder: String) -> Bool { Self.contains(folder, path) }

    /// Names each folder. A folder placed inside another one is already shared with it.
    public static func list(_ paths: [String]) -> [SharedFolder] {
        var kept: [String] = []
        for path in paths where !path.isEmpty && !kept.contains(path) { kept.append(path) }
        kept = kept.filter { path in !kept.contains { $0 != path && contains($0, path) } }
        // Those that cannot be named keep their folder name: the others adapt to it, and a second identical one is left out.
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
