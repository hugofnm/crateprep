import CoreServices
import Foundation

/// Signale tout changement dans un dossier et ses sous-dossiers.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: @Sendable () -> Void

    init?(folder: URL, onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [folder.path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.5,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)) else { return nil }
        self.stream = stream
        // File principale : l'arrêt se fait sur la même, donc aucun rappel ne peut suivre la libération.
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}
