import CratePrepCore
import Foundation
import NetFS
import Observation

/// Lance les sauvegardes l'une après l'autre, seulement quand l'app est ouverte.
@MainActor @Observable
final class BackupCenter {
    enum Phase: Equatable {
        case waiting
        case connecting
        case running(fraction: Double, name: String)
        case finished(MirrorResult)
        case failed(String)
    }

    private(set) var backups: [Backup] = []
    private(set) var phases: [String: Phase] = [:]

    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var queue: [(id: String, isManual: Bool, allowsMassRemoval: Bool)] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var current: (id: String, task: Task<MirrorResult, Error>)?

    init(log: ActivityLog, folder: URL) {
        self.log = log
        self.folder = folder.appendingPathComponent("Sauvegardes")
    }

    func load(_ backups: [Backup]) { self.backups = backups }

    func isRunning(_ id: String) -> Bool {
        switch phases[id] {
        case .waiting, .connecting, .running: true
        default: false
        }
    }

    func add(_ backup: Backup) {
        backups.append(backup)
        onChange()
        start(backup.id)
    }

    /// Les fichiers déjà copiés restent où ils sont.
    func remove(_ id: String) {
        cancel(id)
        backups.removeAll { $0.id == id }
        phases[id] = nil
        try? FileManager.default.removeItem(at: manifest(id))
        onChange()
    }

    func setAutomatic(_ isOn: Bool, for id: String) {
        guard let index = backups.firstIndex(where: { $0.id == id }) else { return }
        backups[index].isAutomatic = isOn
        onChange()
    }

    func start(_ id: String, allowsMassRemoval: Bool = false) { enqueue(id, isManual: true, allowsMassRemoval) }

    /// À l'ouverture, au branchement d'une clé et après un rangement.
    func startAutomatic() {
        for backup in backups where backup.isAutomatic && backup.source.resolve() != nil { enqueue(backup.id, isManual: false, false) }
    }

    func cancel(_ id: String) {
        queue.removeAll { $0.id == id }
        if current?.id == id { current?.task.cancel() } else { phases[id] = nil }
    }

    private func enqueue(_ id: String, isManual: Bool, _ allowsMassRemoval: Bool) {
        guard !isRunning(id) else { return }
        queue.append((id, isManual, allowsMassRemoval))
        phases[id] = .waiting
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !self.queue.isEmpty {
                let next = self.queue.removeFirst()
                await self.run(next.id, isManual: next.isManual, allowsMassRemoval: next.allowsMassRemoval)
            }
            self?.worker = nil
        }
    }

    private func manifest(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }

    private func run(_ id: String, isManual: Bool, allowsMassRemoval: Bool) async {
        guard let backup = backups.first(where: { $0.id == id }) else { return }
        guard let source = backup.source.resolve() else {
            phases[id] = isManual ? .failed("« \(backup.source.volumeName) » n'est pas branchée.") : nil
            return
        }
        var target = backup.resolveTarget()
        if target == nil, let remote = backup.remoteURL {
            phases[id] = .connecting
            await Self.connect(remote, asks: isManual)
            target = backup.resolveTarget()
        }
        guard let target else {
            phases[id] = isManual || backup.remoteURL != nil ? .failed("« \(backup.target.volumeName) » n'est pas accessible.") : nil
            return
        }
        phases[id] = .running(fraction: 0, name: "")
        let manifest = manifest(id), clock = ProgressClock()
        let task = Task.detached(priority: .utility) { [weak self] in
            try FolderMirror.sync(from: source, to: target, manifest: manifest, allowsMassRemoval: allowsMassRemoval) { fraction, name in
                guard clock.isDue() else { return }
                Task { @MainActor in
                    guard let self, self.current?.id == id, case .running = self.phases[id] else { return }
                    self.phases[id] = .running(fraction: fraction, name: name)
                }
            }
        }
        current = (id, task)
        let result = await task.result
        current = nil
        let label = "\(backup.source.volumeName) → \(backup.target.displayPath)"
        guard backups.contains(where: { $0.id == id }) else { return }
        switch result {
        case .success(let result):
            phases[id] = .finished(result)
            if let index = backups.firstIndex(where: { $0.id == id }) { backups[index].lastSuccess = Date() }
            if result.copied + result.retired > 0 {
                log.info("Sauvegarde \(label) : \(result.copied) fichiers copiés (\(result.bytes.formatted(.byteCount(style: .file)))), \(result.retired) mis de côté")
            }
            if result.suspicious > 0 { log.warning("Sauvegarde \(label) : \(result.suspicious) fichiers ont disparu de la clé, la sauvegarde les garde") }
            onChange()
        case .failure(is CancellationError):
            phases[id] = nil
            log.info("Sauvegarde \(label) interrompue")
        case .failure(let error):
            phases[id] = .failed(error.localizedDescription)
            log.error("Sauvegarde \(label) impossible. \(error.localizedDescription)")
        }
    }

    /// Reconnecte un partage avec les identifiants du trousseau. macOS ne les demande que si l'utilisateur vient de lancer la sauvegarde.
    private static func connect(_ url: URL, asks: Bool) async {
        await Task.detached {
            let options = NSMutableDictionary()
            if !asks { options[kNAUIOptionKey] = kNAUIOptionNoUI }
            _ = NetFSMountURLSync(url as CFURL, nil, nil, nil, options as CFMutableDictionary, nil, nil)
        }.value
    }
}

/// Limite l'affichage de l'avancement à cinq fois par seconde.
private final class ProgressClock: @unchecked Sendable {
    // Utilisée par une seule tâche à la fois.
    private var last = Date.distantPast

    func isDue() -> Bool {
        guard Date().timeIntervalSince(last) > 0.2 else { return false }
        last = Date()
        return true
    }
}
