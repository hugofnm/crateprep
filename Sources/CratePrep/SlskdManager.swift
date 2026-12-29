import CratePrepCore
import Foundation

/// Manages the slskd binary: download, configuration and process life cycle.
final class SlskdManager: @unchecked Sendable {
    let baseDir: URL
    let binaryURL: URL
    let configURL: URL
    let dataDir: URL
    /// Output of slskd since it was last started.
    let logURL: URL
    /// History of transfers, kept by slskd.
    var historyURL: URL { dataDir.appendingPathComponent("data/transfers.db") }
    let apiKey: String
    let port: Int

    private var process: Process?
    private let session: URLSession

    /// Called if slskd stops without being asked to.
    var onUnexpectedExit: (@Sendable () -> Void)?

    var isInstalled: Bool { FileManager.default.fileExists(atPath: binaryURL.path) }
    var isRunning: Bool { process?.isRunning == true }

    init(appSupport: URL, session: URLSession = .shared) {
        baseDir = appSupport.appendingPathComponent("slskd")
        binaryURL = baseDir.appendingPathComponent("slskd")
        configURL = baseDir.appendingPathComponent("appsettings.yml")
        dataDir = baseDir.appendingPathComponent("data")
        logURL = baseDir.appendingPathComponent("slskd.log")
        // CRATEPREP_PORT avoids running into another copy of the app during a test.
        port = ProcessInfo.processInfo.environment["CRATEPREP_PORT"].flatMap { Int($0) } ?? 50300
        self.session = session

        let keyFile = baseDir.appendingPathComponent(".api_key")
        if let saved = try? String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            apiKey = saved
        } else {
            let generated = UUID().uuidString
            try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            try? generated.write(to: keyFile, atomically: true, encoding: .utf8)
            apiKey = generated
        }
    }

    // MARK: - Installation

    func install(progress: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        progress(L("Looking for the latest version…"))
        let releaseURL = URL(string: "https://api.github.com/repos/slskd/slskd/releases/latest")!
        var releaseRequest = URLRequest(url: releaseURL, timeoutInterval: 15)
        releaseRequest.setValue("CratePrep", forHTTPHeaderField: "User-Agent")
        let (releaseData, _) = try await session.data(for: releaseRequest)
        guard let release = try JSONSerialization.jsonObject(with: releaseData) as? [String: Any],
              let assets = release["assets"] as? [[String: Any]] else {
            throw SlskdInstallError.releaseFetch
        }

        #if arch(arm64)
        let suffix = "osx-arm64.zip"
        #else
        let suffix = "osx-x64.zip"
        #endif

        guard let asset = assets.first(where: { ($0["name"] as? String)?.hasSuffix(suffix) == true }),
              let downloadURLString = asset["browser_download_url"] as? String,
              let downloadURL = URL(string: downloadURLString) else {
            throw SlskdInstallError.noAsset
        }

        progress(L("Downloading slskd…"))
        var downloadRequest = URLRequest(url: downloadURL, timeoutInterval: 300)
        downloadRequest.setValue("CratePrep", forHTTPHeaderField: "User-Agent")
        let (zipData, response) = try await session.data(for: downloadRequest)
        guard (response as? HTTPURLResponse)?.statusCode == 200, zipData.count > 1_000_000 else {
            throw SlskdInstallError.downloadFailed
        }

        progress(L("Installing…"))
        let zipFile = baseDir.appendingPathComponent("slskd-download.zip")
        try zipData.write(to: zipFile)
        defer { try? fm.removeItem(at: zipFile) }

        let extractDir = baseDir.appendingPathComponent("extract")
        try? fm.removeItem(at: extractDir)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractDir) }

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-o", zipFile.path, "-d", extractDir.path]
        unzip.standardOutput = FileHandle.nullDevice
        unzip.standardError = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw SlskdInstallError.extractFailed }

        // The binary is either directly in extract/, or in a subfolder.
        let binary = Self.findBinary(in: extractDir)
        guard let binary else { throw SlskdInstallError.binaryNotFound }

        if fm.fileExists(atPath: binaryURL.path) { try fm.removeItem(at: binaryURL) }
        try fm.moveItem(at: binary, to: binaryURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", binaryURL.path]
        try? xattr.run()
        xattr.waitUntilExit()

        progress(L("Ready"))
    }

    private static func findBinary(in dir: URL) -> URL? {
        let fm = FileManager.default
        let direct = dir.appendingPathComponent("slskd")
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        for item in contents where item.hasDirectoryPath {
            let nested = item.appendingPathComponent("slskd")
            if fm.fileExists(atPath: nested.path) { return nested }
        }
        return nil
    }

    // MARK: - Configuration

    // slskd refuses to start if a value is invalid (0 is forbidden for `slots` and `retention`).
    // Do not add `retention.files.complete`: slskd would delete files from the download folder.
    func writeConfig(username: String, password: String, finishedDir: URL, incompleteDir: URL, sharedFolders: [String]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: incompleteDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: finishedDir, withIntermediateDirectories: true)

        let shares = sharedFolders.isEmpty ? " []" : sharedFolders.map { "\n    - '\(Self.escapeYAML($0))'" }.joined()
        // No `no_share_scan`: without a scan, the share index does not exist and every search
        // received from the network writes an error (hundreds of MB of logs within a few hours).
        let yaml = """
        soulseek:
          username: '\(Self.escapeYAML(username))'
          password: '\(Self.escapeYAML(password))'
          listen_port: \(port + 1)
          diagnostic_level: Warning
        directories:
          downloads: '\(Self.escapeYAML(finishedDir.path))'
          incomplete: '\(Self.escapeYAML(incompleteDir.path))'
        shares:
          directories:\(shares)
        logger:
          disk: false
        transfers:
          upload:
            slots: 1
          download:
            retry:
              attempts: 1
        web:
          port: \(port)
          https:
            disabled: true
          authentication:
            disabled: false
            api_keys:
              crateprep:
                key: '\(apiKey)'
                role: administrator
        remote_configuration: false
        retention:
          files:
            incomplete: 60
        """
        try yaml.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private static func escapeYAML(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "''")
    }

    // MARK: - Lifecycle

    func start() throws {
        guard isInstalled else { throw SlskdInstallError.binaryNotFound }
        stop()
        stopOrphans()

        // Required at startup next to the binary, even without a web interface.
        let fm = FileManager.default
        try fm.createDirectory(at: baseDir.appendingPathComponent("wwwroot"), withIntermediateDirectories: true)
        try Data().write(to: logURL)
        // Logs from older versions, sometimes huge; slskd now writes to `logURL`.
        AudioScanner.sweep(dataDir.appendingPathComponent("logs"), olderThan: 0)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = [
            "--app-dir", dataDir.path,
            "--config", configURL.path,
            "--no-logo",
            "--no-color",
            "--headless",
        ]
        proc.environment = ProcessInfo.processInfo.environment
        proc.standardOutput = log
        proc.standardError = log
        proc.qualityOfService = .utility
        proc.terminationHandler = { [weak self] _ in self?.onUnexpectedExit?() }
        try proc.run()
        process = proc
    }

    func stop() {
        guard let proc = process, proc.isRunning else { process = nil; return }
        proc.terminationHandler = nil
        proc.terminate()
        proc.waitUntilExit()
        process = nil
    }

    /// After a crash of the app, its slskd keeps running and prevents any other from starting.
    /// Only a process without a parent is stopped: the slskd of another open copy of the app is left alone.
    private func stopOrphans() {
        // `resolvingSymlinksInPath` would not give the path as the system knows it.
        guard let real = realpath(binaryURL.path, nil) else { return }
        defer { free(real) }
        let path = String(cString: real)
        func isOrphan(_ pid: pid_t) -> Bool {
            var info = proc_bsdinfo(), buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid == 1,
                  proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
            return String(cString: buffer) == path
        }
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        let orphans = pids.prefix(max(0, count)).filter { $0 > 1 && isOrphan($0) }
        for pid in orphans { kill(pid, SIGTERM) }
        for _ in 0..<30 where orphans.contains(where: isOrphan) { usleep(100_000) }
        for pid in orphans where isOrphan(pid) { kill(pid, SIGKILL) }
    }

    /// Waits until slskd is logged in to the Soulseek server, up to 30 seconds.
    func waitForLogin() async throws {
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(500))
            guard isRunning else { throw SlskdStartError.exited(lastLogMessage()) }
            if await isLoggedIn() { return }
        }
        throw SlskdStartError.notLoggedIn(lastLogMessage())
    }

    func isLoggedIn() async -> Bool {
        guard let url = URL(string: "\(hostURL)/api/v0/server") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let server = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return server["isLoggedIn"] as? Bool == true
    }

    /// Last warning or last error of the log, otherwise its last line that is not routine information.
    func lastLogMessage() -> String? {
        guard let log = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        let lines = log.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let problem = lines.last { line in ["WRN]", "ERR]", "FTL]"].contains { line.contains($0) } }
        guard let line = problem ?? lines.last(where: { line in !["INF]", "DBG]", "VRB]"].contains { line.contains($0) } }) else { return nil }
        // Removes the "[20:15:24 ERR] " prefix.
        guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else { return line }
        return line[line.index(after: end)...].trimmingCharacters(in: .whitespaces)
    }

    var hostURL: String { "http://localhost:\(port)" }

    deinit { stop() }
}

enum SlskdInstallError: LocalizedError {
    case releaseFetch, noAsset, downloadFailed, extractFailed, binaryNotFound

    var errorDescription: String? {
        switch self {
        case .releaseFetch: L("The latest version of slskd could not be found.")
        case .noAsset: L("No macOS version available.")
        case .downloadFailed: L("slskd could not be downloaded.")
        case .extractFailed: L("The archive could not be extracted.")
        case .binaryNotFound: L("The slskd binary could not be found.")
        }
    }
}

enum SlskdStartError: LocalizedError {
    case exited(String?), notLoggedIn(String?)

    var errorDescription: String? {
        switch self {
        case .exited(let detail): L("slskd stopped during startup. \(detail ?? "")")
        case .notLoggedIn(let detail): L("Could not connect to Soulseek. \(detail ?? "")")
        }
    }
}
