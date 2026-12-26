import Foundation
import Testing
@testable import CratePrepCore

struct MirrorTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CratePrepMirror-\(UUID().uuidString)")
    var key: URL { root.appendingPathComponent("drive") }
    var copy: URL { root.appendingPathComponent("copie") }
    var manifest: URL { root.appendingPathComponent("registre.json") }

    func write(_ text: String, _ path: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String, in folder: URL) -> String? { try? String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8) }

    func delete(_ path: String, in folder: URL) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(path)) }

    func sync(_ allowsMassRemoval: Bool = false) throws -> MirrorResult {
        try FolderMirror.sync(from: key, to: copy, manifest: manifest, allowsMassRemoval: allowsMassRemoval)
    }

    @Test func copiesOnlyChangesAndNeverDeletes() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("one", "COM/Été.mp3", in: key)
        try write("base", "PIONEER/rekordbox/export.pdb", in: key)
        try write("x", "._Été.mp3", in: key)
        try write("x", ".Trashes/501/old.mp3", in: key)
        try write("mine", "COM/À moi.txt", in: copy)
        var result = try sync()
        #expect(result.copied == 2 && result.retired == 0)
        #expect(read("COM/Été.mp3", in: copy) == "one")
        #expect(read("PIONEER/rekordbox/export.pdb", in: copy) == "base")
        #expect(read(".Trashes/501/old.mp3", in: copy) == nil && read("._Été.mp3", in: copy) == nil)
        #expect(try sync() == MirrorResult())

        try write("one modified", "COM/Été.mp3", in: key)
        try delete("PIONEER/rekordbox/export.pdb", in: key)
        result = try sync()
        #expect(result.copied == 1 && result.retired == 1)
        #expect(read("COM/Été.mp3", in: copy) == "one modified")
        #expect(read("PIONEER/rekordbox/export.pdb", in: copy) == nil)
        #expect(read("Removed files/PIONEER/rekordbox/export.pdb", in: copy) == "base")
        #expect(read("COM/À moi.txt", in: copy) == "mine")
        // The drive itself is never modified.
        #expect(read("COM/Été.mp3", in: key) == "one modified")
        #expect(try sync() == MirrorResult())
    }

    @Test func keepsForeignFilesInTheWay() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("from the drive", "a.mp3", in: key)
        try write("same", "b.mp3", in: key)
        try write("not ours", "a.mp3", in: copy)
        try write("same", "b.mp3", in: copy)
        let result = try sync()
        #expect(result.copied == 1)
        #expect(read("a.mp3", in: copy) == "from the drive")
        #expect(read("Removed files/a.mp3", in: copy) == "not ours")
        // Deleted from the copy by hand: it comes back.
        try delete("b.mp3", in: copy)
        #expect(try sync().copied == 1)
        #expect(read("b.mp3", in: copy) == "same")
    }

    /// Backups made by versions of the app that were only in French.
    @Test func renamesTheFormerFolderOfRemovedFiles() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("a", "a.mp3", in: key)
        try write("old", "Fichiers retirés/b.mp3", in: copy)
        _ = try sync()
        #expect(read("Removed files/b.mp3", in: copy) == "old" && read("Fichiers retirés/b.mp3", in: copy) == nil)
    }

    @Test func keepsUsingFormerFolders() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(LegacyFolder.url("New", formerly: "Ancien", in: root.path).lastPathComponent == "New")
        try write("a", "Ancien/a", in: root)
        #expect(LegacyFolder.url("New", formerly: "Ancien", in: root.path).lastPathComponent == "Ancien")
        #expect(LegacyFolder.moved("New", formerly: "Ancien", in: root).lastPathComponent == "New")
        #expect(read("New/a", in: root) == "a" && read("Ancien/a", in: root) == nil)
    }

    @Test func emptiedKeyDoesNotEmptyTheBackup() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<40 { try write("\(i)", "\(i).mp3", in: key) }
        _ = try sync()
        for i in 0..<39 { try delete("\(i).mp3", in: key) }
        let result = try sync()
        #expect(result.suspicious == 39 && result.retired == 0)
        #expect(read("5.mp3", in: copy) == "5")
        #expect(try sync(true).retired == 39)
        #expect(read("Removed files/5.mp3", in: copy) == "5")
        try FileManager.default.removeItem(at: key)
        #expect(throws: MirrorError.self) { try sync() }
        #expect(read("39.mp3", in: copy) == "39")
    }

    @Test func refusesACopyInsideTheKey() {
        #expect(Backup.overlap(URL(fileURLWithPath: "/Volumes/A"), URL(fileURLWithPath: "/Volumes/A/copie")))
        #expect(!Backup.overlap(URL(fileURLWithPath: "/Volumes/A"), URL(fileURLWithPath: "/Volumes/AB")))
    }
}
