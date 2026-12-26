import CratePrepCore
import Foundation
import NetFS
import Observation

/// Runs the backups one after the other, only while the app is open.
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
    /// A drive has been recreated: what pointed to the old one must point to the new one.
    @ObservationIgnored var onRestore: (_ old: Destination, _ new: Destination) -> Void = { _, _ in }
    @ObservationIgnored private let log: ActivityLog
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var queue: [(id: String, isManual: Bool, allowsMassRemoval: Bool, restoresTo: Destination?)] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var current: (id: String, task: Task<MirrorResult, Error>)?

    init(log: ActivityLog, folder: URL) {
        self.log = log
        self.folder = LegacyFolder.moved("Backups", formerly: "Sauvegardes", in: folder)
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

    /// The files already copied stay where they are.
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

    /// Recreates a drive from its backup.
    func restore(_ id: String, to key: Destination) { enqueue(id, isManual: true, false, restoresTo: key) }

    /// The same drive, under another name.
    func rename(_ old: Destination, to new: Destination) {
        for index in backups.indices {
            if backups[index].source.isOnSameVolume(as: old) { backups[index].source = backups[index].source.moved(to: new) }
            if backups[index].target.isOnSameVolume(as: old) { backups[index].target = backups[index].target.moved(to: new) }
        }
        onChange()
    }

    /// On launch, when a drive is plugged in and after filing.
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
            phases[id] = isManual ? .failed(L("“\(backup.source.volumeName)” is not plugged in.")) : nil
            return
        }
        var target = backup.resolveTarget()
        if target == nil, let remote = backup.remoteURL {
            phases[id] = .connecting
            await Self.connect(remote, asks: isManual)
            target = backup.resolveTarget()
        }
        guard let target else {
            phases[id] = isManual || backup.remoteURL != nil ? .failed(L("“\(backup.target.volumeName)” is not accessible.")) : nil
            return
        }
        guard !Backup.overlap(source, target) else {
            phases[id] = .failed(L("The copy cannot be on the drive itself."))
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
                log.info(L("Backup \(label): \(result.copied) files copied (\(result.bytes.formatted(.byteCount(style: .file)))), \(result.retired) set aside"))
            }
            if result.suspicious > 0 { log.warning(L("Backup \(label): \(result.suspicious) files have disappeared from the drive, the backup keeps them")) }
            onChange()
        case .failure(is CancellationError):
            phases[id] = nil
            log.info(L("Backup \(label) interrupted"))
        case .failure(let error):
            phases[id] = .failed(error.localizedDescription)
            log.error(L("Backup \(label) failed. \(error.localizedDescription)"))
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
            phases[id] = .failed(L("The backup or the drive is not accessible."))
            return
        }
        guard !Backup.overlap(source, target) else {
            phases[id] = .failed(L("The backup is on this drive."))
            return
        }
        // Single-use register: nothing can be removed from the drive.
        let register = folder.appendingPathComponent("restore-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: register) }
        let result = await mirror(id, from: source, to: target, manifest: register, allowsMassRemoval: false)
        switch result {
        case .success(let result):
            phases[id] = nil
            log.info(L("Drive “\(key.volumeName)” restored: \(result.copied) files copied (\(result.bytes.formatted(.byteCount(style: .file))))"))
            for index in backups.indices where backups[index].source.isOnSameVolume(as: backup.source) { backups[index].source = key }
            onRestore(backup.source, key)
            onChange()
        case .failure(is CancellationError):
            phases[id] = nil
            log.info(L("Restore interrupted"))
        case .failure(let error):
            phases[id] = .failed(L("Restore failed. \(error.localizedDescription)"))
            log.error(L("Restore failed. \(error.localizedDescription)"))
        }
    }

    /// Reconnects a share with the credentials from the keychain. macOS asks for them only if the user has just started the backup.
    private static func connect(_ url: URL, asks: Bool) async {
        await Task.detached {
            let options = NSMutableDictionary()
            if !asks { options[kNAUIOptionKey] = kNAUIOptionNoUI }
            _ = NetFSMountURLSync(url as CFURL, nil, nil, nil, options as CFMutableDictionary, nil, nil)
        }.value
    }
}

/// Limits the progress display to five times per second.
private final class ProgressClock: @unchecked Sendable {
    // Used by a single task at a time.
    private var last = Date.distantPast

    func isDue() -> Bool {
        guard Date().timeIntervalSince(last) > 0.2 else { return false }
        last = Date()
        return true
    }
}
