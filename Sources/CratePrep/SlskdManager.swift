import CratePrepCore
import Foundation

/// Gère le binaire slskd : téléchargement, configuration et cycle de vie du processus.
final class SlskdManager: @unchecked Sendable {
    let baseDir: URL
    let binaryURL: URL
    let configURL: URL
    let dataDir: URL
    /// Sortie de slskd depuis son dernier démarrage.
    let logURL: URL
    /// Historique des transferts, tenu par slskd.
    var historyURL: URL { dataDir.appendingPathComponent("data/transfers.db") }
    let apiKey: String
    let port: Int

    private var process: Process?
    private let session: URLSession

    /// Appelé si slskd s'arrête sans qu'on le lui demande.
    var onUnexpectedExit: (@Sendable () -> Void)?

    var isInstalled: Bool { FileManager.default.fileExists(atPath: binaryURL.path) }
    var isRunning: Bool { process?.isRunning == true }

    init(appSupport: URL, session: URLSession = .shared) {
        baseDir = appSupport.appendingPathComponent("slskd")
        binaryURL = baseDir.appendingPathComponent("slskd")
        configURL = baseDir.appendingPathComponent("appsettings.yml")
        dataDir = baseDir.appendingPathComponent("data")
        logURL = baseDir.appendingPathComponent("slskd.log")
        // CRATEPREP_PORT évite de croiser une autre copie de l'app pendant un essai.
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

        progress("Recherche de la dernière version…")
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

        progress("Téléchargement de slskd…")
        var downloadRequest = URLRequest(url: downloadURL, timeoutInterval: 300)
        downloadRequest.setValue("CratePrep", forHTTPHeaderField: "User-Agent")
        let (zipData, response) = try await session.data(for: downloadRequest)
        guard (response as? HTTPURLResponse)?.statusCode == 200, zipData.count > 1_000_000 else {
            throw SlskdInstallError.downloadFailed
        }

        progress("Installation…")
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

        // Le binaire est soit directement dans extract/, soit dans un sous-dossier.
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

        progress("Prêt")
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

    // slskd refuse de démarrer si une valeur est invalide (0 est interdit pour `slots` et `retention`).
    // Ne pas ajouter `retention.files.complete` : slskd effacerait des fichiers du dossier de téléchargement.
    func writeConfig(username: String, password: String, finishedDir: URL, incompleteDir: URL, sharedFolders: [String]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: incompleteDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: finishedDir, withIntermediateDirectories: true)

        let shares = sharedFolders.isEmpty ? " []" : sharedFolders.map { "\n    - '\(Self.escapeYAML($0))'" }.joined()
        // Pas de `no_share_scan` : sans analyse, l'index des partages n'existe pas et chaque recherche
        // reçue du réseau écrit une erreur (des centaines de Mo de journal en quelques heures).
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

        // Exigé au démarrage à côté du binaire, même sans interface web.
        let fm = FileManager.default
        try fm.createDirectory(at: baseDir.appendingPathComponent("wwwroot"), withIntermediateDirectories: true)
        try Data().write(to: logURL)
        // Journaux d'anciennes versions, parfois énormes ; slskd écrit désormais dans `logURL`.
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

    /// Attend que slskd soit identifié auprès du serveur Soulseek, jusqu'à 30 secondes.
    func waitForLogin() async throws {
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(500))
            guard isRunning else { throw SlskdStartError.exited(lastLogMessage()) }
            if await isLoggedIn() { return }
        }
        throw SlskdStartError.notLoggedIn(lastLogMessage())
    }

    private func isLoggedIn() async -> Bool {
        guard let url = URL(string: "\(hostURL)/api/v0/server") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let server = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return server["isLoggedIn"] as? Bool == true
    }

    /// Dernier avertissement ou dernière erreur du log, sinon sa dernière ligne.
    func lastLogMessage() -> String? {
        guard let log = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        let lines = log.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let problem = lines.last { line in ["WRN]", "ERR]", "FTL]"].contains { line.contains($0) } }
        guard let line = problem ?? lines.last else { return nil }
        // Retire le préfixe « [20:15:24 ERR] ».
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
        case .releaseFetch: "Impossible de trouver la dernière version de slskd."
        case .noAsset: "Pas de version macOS disponible."
        case .downloadFailed: "Le téléchargement de slskd a échoué."
        case .extractFailed: "Impossible d'extraire l'archive."
        case .binaryNotFound: "Le binaire slskd est introuvable."
        }
    }
}

enum SlskdStartError: LocalizedError {
    case exited(String?), notLoggedIn(String?)

    var errorDescription: String? {
        switch self {
        case .exited(let detail): "slskd s'est arrêté au démarrage. \(detail ?? "")"
        case .notLoggedIn(let detail): "Connexion à Soulseek impossible. \(detail ?? "")"
        }
    }
}
