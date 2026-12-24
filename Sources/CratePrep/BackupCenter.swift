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
    /// Une clé a été recréée : ce qui visait l'ancienne doit viser la nouvelle.
    @ObservationIgnored var onRestore: (_ old: Destination, _ new: Destination) -> Void = { _, _ in }
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var queue: [(id: String, isManual: Bool, allowsMassRemoval: Bool, restoresTo: Destination?)] = []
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

    /// Recrée une clé à partir de sa sauvegarde.
    func restore(_ id: String, to key: Destination) { enqueue(id, isManual: true, false, restoresTo: key) }

    /// La même clé, sous un autre nom.
    func rename(_ old: Destination, to new: Destination) {
        for index in backups.indices {
            if backups[index].source.isOnSameVolume(as: old) { backups[index].source = backups[index].source.moved(to: new) }
            if backups[index].target.isOnSameVolume(as: old) { backups[index].target = backups[index].target.moved(to: new) }
        }
        onChange()
    }

    /// À l'ouverture, au branchement d'une clé et après un rangement.
    func startAutomatic() {
        for backup in backups where backup.isAutomatic && backup.source.resolve() != nil { enqueue(backup.id, isManual: false, false) }
    }

    func cancel(_ id: String) {
        queue.removeAll { $0.id == id }
        if current?.id == id { current?.task.cancel() } else { phases[id] = nil }
    }

    private func enqueue(_ id: String, isManual: Bool, _ allowsMassRemoval: Bool, restoresTo key: Destination? = nil) {
        guard !isRunning(id) else { return }
        queue.append((id, isManual, allowsMassRemoval, key))
        phases[id] = .waiting
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !self.queue.isEmpty {
                let next = self.queue.removeFirst()
                if let key = next.restoresTo {
                    await self.runRestore(next.id, to: key)
                    continue
                }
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
        guard !Backup.overlap(source, target) else {
            phases[id] = .failed("La copie ne peut pas être sur la clé elle-même.")
            return
        }
        let result = await mirror(id, from: source, to: target, manifest: manifest(id), allowsMassRemoval: allowsMassRemoval)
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

    private func mirror(_ id: String, from source: URL, to target: URL, manifest: URL, allowsMassRemoval: Bool) async -> Result<MirrorResult, Error> {
        phases[id] = .running(fraction: 0, name: "")
        let clock = ProgressClock()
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
        defer { current = nil }
        return await task.result
    }

    private func runRestore(_ id: String, to key: Destination) async {
        guard let backup = backups.first(where: { $0.id == id }) else { return }
        var source = backup.resolveTarget()
        if source == nil, let remote = backup.remoteURL {
            phases[id] = .connecting
            await Self.connect(remote, asks: true)
            source = backup.resolveTarget()
        }
        guard let source, let target = key.resolve() else {
            phases[id] = .failed("La sauvegarde ou la clé n'est pas accessible.")
            return
        }
        guard !Backup.overlap(source, target) else {
            phases[id] = .failed("La sauvegarde est sur cette clé.")
            return
        }
        // Registre à usage unique : rien ne peut être retiré de la clé.
        let register = folder.appendingPathComponent("restauration-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: register) }
        let result = await mirror(id, from: source, to: target, manifest: register, allowsMassRemoval: false)
        switch result {
        case .success(let result):
            phases[id] = nil
            log.info("Clé « \(key.volumeName) » restaurée : \(result.copied) fichiers copiés (\(result.bytes.formatted(.byteCount(style: .file))))")
            for index in backups.indices where backups[index].source.isOnSameVolume(as: backup.source) { backups[index].source = key }
            onRestore(backup.source, key)
            onChange()
        case .failure(is CancellationError):
            phases[id] = nil
            log.info("Restauration interrompue")
        case .failure(let error):
            phases[id] = .failed("Restauration impossible. \(error.localizedDescription)")
            log.error("Restauration impossible. \(error.localizedDescription)")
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
