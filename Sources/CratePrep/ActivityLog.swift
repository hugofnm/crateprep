import Foundation
import Observation

/// Journal de l'app : affiché dans les téléchargements et gardé dans un fichier.
@MainActor @Observable
final class ActivityLog {
    enum Level: String { case info = "INFO", warning = "ATTENTION", error = "ERREUR" }

    struct Line: Identifiable {
        let id: Int
        let date: Date
        let level: Level
        let text: String

        var formatted: String {
            "\(date.formatted(.iso8601.dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon))) \(level.rawValue) \(text)"
        }
    }

    /// Du plus ancien au plus récent.
    private(set) var lines: [Line] = []
    @ObservationIgnored let fileURL: URL
    @ObservationIgnored private var handle: FileHandle?
    @ObservationIgnored private var nextID = 0

    init(folder: URL) {
        fileURL = folder.appendingPathComponent("journal.log")
        let fm = FileManager.default
        // Repart de zéro au-delà de 2 Mo, en gardant le précédent.
        if let size = try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? Int, size > 2_000_000 {
            let old = folder.appendingPathComponent("journal-precedent.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: fileURL, to: old)
        }
        if !fm.fileExists(atPath: fileURL.path) { fm.createFile(atPath: fileURL.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
    }

    func info(_ text: String) { add(.info, text) }
    func warning(_ text: String) { add(.warning, text) }
    func error(_ text: String) { add(.error, text) }

    func clear() { lines = [] }

    private func add(_ level: Level, _ text: String) {
        let line = Line(id: nextID, date: Date(), level: level, text: text)
        nextID += 1
        lines.append(line)
        if lines.count > 1000 { lines.removeFirst(lines.count - 1000) }
        try? handle?.write(contentsOf: Data((line.formatted + "\n").utf8))
    }
}
