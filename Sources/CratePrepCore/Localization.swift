import Foundation

/// Text in the language of the app. The translations are in `Resources/Localizable.xcstrings`; without them, the English key is shown.
public func L(_ key: String.LocalizationValue) -> String { String(localized: key) }

/// Folders created by versions of the app that were only in French.
public enum LegacyFolder {
    /// Renames the old folder. If that fails, the old one is still used.
    public static func moved(_ name: String, formerly old: String, in folder: URL) -> URL {
        let manager = FileManager.default, new = folder.appendingPathComponent(name), former = folder.appendingPathComponent(old)
        guard manager.fileExists(atPath: former.path), !manager.fileExists(atPath: new.path) else { return new }
        return (try? manager.moveItem(at: former, to: new)) == nil ? former : new
    }

    /// Keeps the old folder when it exists: saved tracks point to files inside it.
    public static func url(_ name: String, formerly old: String, in folder: String) -> URL {
        let parent = URL(fileURLWithPath: folder), former = parent.appendingPathComponent(old)
        return FileManager.default.fileExists(atPath: former.path) ? former : parent.appendingPathComponent(name)
    }
}
