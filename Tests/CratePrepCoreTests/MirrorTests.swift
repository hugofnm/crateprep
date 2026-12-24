import Foundation
import Testing
@testable import CratePrepCore

struct MirrorTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CratePrepMirror-\(UUID().uuidString)")
    var key: URL { root.appendingPathComponent("clé") }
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
        try write("un", "COM/Été.mp3", in: key)
        try write("base", "PIONEER/rekordbox/export.pdb", in: key)
        try write("x", "._Été.mp3", in: key)
        try write("x", ".Trashes/501/vieux.mp3", in: key)
        try write("perso", "COM/À moi.txt", in: copy)
        var result = try sync()
        #expect(result.copied == 2 && result.retired == 0)
        #expect(read("COM/Été.mp3", in: copy) == "un")
        #expect(read("PIONEER/rekordbox/export.pdb", in: copy) == "base")
        #expect(read(".Trashes/501/vieux.mp3", in: copy) == nil && read("._Été.mp3", in: copy) == nil)
        #expect(try sync() == MirrorResult())

        try write("un modifié", "COM/Été.mp3", in: key)
        try delete("PIONEER/rekordbox/export.pdb", in: key)
        result = try sync()
        #expect(result.copied == 1 && result.retired == 1)
        #expect(read("COM/Été.mp3", in: copy) == "un modifié")
        #expect(read("PIONEER/rekordbox/export.pdb", in: copy) == nil)
        #expect(read("Fichiers retirés/PIONEER/rekordbox/export.pdb", in: copy) == "base")
        #expect(read("COM/À moi.txt", in: copy) == "perso")
        // La clé elle-même n'est jamais modifiée.
        #expect(read("COM/Été.mp3", in: key) == "un modifié")
        #expect(try sync() == MirrorResult())
    }

    @Test func keepsForeignFilesInTheWay() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("de la clé", "a.mp3", in: key)
        try write("pareil", "b.mp3", in: key)
        try write("pas à nous", "a.mp3", in: copy)
        try write("pareil", "b.mp3", in: copy)
        let result = try sync()
        #expect(result.copied == 1)
        #expect(read("a.mp3", in: copy) == "de la clé")
        #expect(read("Fichiers retirés/a.mp3", in: copy) == "pas à nous")
        // Effacé de la copie à la main : il revient.
        try delete("b.mp3", in: copy)
        #expect(try sync().copied == 1)
        #expect(read("b.mp3", in: copy) == "pareil")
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
        #expect(read("Fichiers retirés/5.mp3", in: copy) == "5")
        try FileManager.default.removeItem(at: key)
        #expect(throws: MirrorError.self) { try sync() }
        #expect(read("39.mp3", in: copy) == "39")
    }

    @Test func refusesACopyInsideTheKey() {
        #expect(Backup.overlap(URL(fileURLWithPath: "/Volumes/A"), URL(fileURLWithPath: "/Volumes/A/copie")))
        #expect(!Backup.overlap(URL(fileURLWithPath: "/Volumes/A"), URL(fileURLWithPath: "/Volumes/AB")))
    }
}
