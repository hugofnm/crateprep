import CratePrepCore
import SwiftUI

extension DownloadItem {
    var failure: String? { if case .failed(let message) = phase { message } else { nil } }

    var shortStatus: String {
        switch phase {
        case .queued: "En attente"
        case .searching: "Recherche…"
        case .found: "Trouvé, attend son tour"
        case .waiting: transfer?.placeInQueue.map { "File d'attente, n° \($0)" } ?? "File d'attente"
        case .downloading: "Téléchargement"
        case .done: "Terminé"
        case .failed(let message): message
        }
    }
}

/// Avancement des téléchargements Soulseek et journal.
struct DownloadsView: View {
    static let selectionID = "downloads"

    private enum Tab { case downloads, log }

    @Environment(AppModel.self) private var model
    @State private var tab = Tab.downloads

    var body: some View {
        VStack(spacing: 0) {
            Picker("Affichage", selection: $tab) {
                Text("Téléchargements").tag(Tab.downloads)
                Text("Journal").tag(Tab.log)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320).padding(12)
            Divider()
            switch tab {
            case .downloads: list
            case .log: LogView()
            }
        }
        .navigationTitle("Téléchargements")
        .navigationSubtitle(subtitle)
        .toolbar {
            Button("Effacer les terminés", systemImage: "checkmark.circle") { model.downloads.clearFinished() }
                .help("Retire de la liste les téléchargements terminés ou en échec")
                .disabled(!model.downloads.items.contains(where: \.isFinished))
            Button("Tout annuler", systemImage: "xmark.circle") { model.cancelAllDownloads() }
                .help("Annule tout ce qui est en cours ou en attente")
                .disabled(model.downloads.activeCount == 0)
        }
    }

    private var subtitle: String {
        switch model.slskdStatus {
        case .running:
            if !model.downloads.isOnline, model.downloads.activeCount > 0 { return "Serveur Soulseek déconnecté, reconnexion…" }
            let count = model.downloads.items.filter { $0.phase == .downloading }.count
            return count > 0 ? "\(count) en cours · \(Self.speed(model.downloads.totalSpeed))" : "Connecté"
        case .starting, .installing: return "Connexion à Soulseek…"
        case .error: return "Soulseek en erreur, voir le journal"
        case .stopped, .notInstalled: return "Soulseek arrêté, voir les réglages"
        }
    }

    private var list: some View {
        List {
            section("En cours") { $0.isTransferring || $0.phase == .searching }
            section("En attente") { $0.phase == .queued || $0.phase == .found }
            section("Échecs") { $0.failure != nil }
            section("Terminés") { $0.phase == .done }
        }
        .listStyle(.inset)
        .overlay {
            if model.downloads.items.isEmpty {
                ContentUnavailableView("Aucun téléchargement", systemImage: "arrow.down.circle",
                                       description: Text("Coche des morceaux manquants dans une playlist, puis lance leur téléchargement."))
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ matches: (DownloadItem) -> Bool) -> some View {
        let items = model.downloads.items.filter(matches)
        if !items.isEmpty {
            Section("\(title) (\(items.count))") { ForEach(items) { DownloadRow(item: $0) } }
        }
    }

    static func speed(_ bytes: Double) -> String { "\(Int64(bytes).formatted(.byteCount(style: .file)))/s" }
}

private struct DownloadRow: View {
    @Environment(AppModel.self) private var model
    var item: DownloadItem

    var body: some View {
        HStack(spacing: 12) {
            Artwork(track: item.track, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.track.title).lineLimit(1)
                    Text(item.track.artist).foregroundStyle(.secondary).lineLimit(1)
                }
                if item.isTransferring { ProgressView(value: item.fraction).accessibilityLabel("Avancement") }
                if item.phase == .searching { ProgressView().progressViewStyle(.linear) }
                Text(detail).font(.caption).monospacedDigit().lineLimit(2)
                    .foregroundStyle(item.failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .help(item.current?.file.filename ?? "")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.failure != nil {
                if let search = model.search(for: item) {
                    Button("Recherche manuelle", systemImage: "magnifyingglass") { model.manualSearch = search }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Choisir soi-même un fichier")
                }
                Button("Réessayer", systemImage: "arrow.clockwise") { model.downloads.retry(item.id) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Réessayer")
            }
            Button(item.isFinished ? "Retirer" : "Annuler", systemImage: "xmark.circle") { model.cancelDownload(item.id) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                .help(item.isFinished ? "Retirer de la liste" : "Annuler")
        }
        .padding(.vertical, 4)
        .contextMenu {
            if let username = item.current?.username {
                Button("Bloquer \(username)") { model.block(username) }.disabled(model.settings.soulseek.blockedUsers.contains(username))
            }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if item.phase == .downloading {
            let style = ByteCountFormatStyle(style: .file)
            parts.append("\(item.bytes.formatted(style)) sur \(item.size.formatted(style))")
            parts.append(DownloadsView.speed(item.speed))
            if item.speed > 0 {
                let left = Double(item.size - item.bytes) / item.speed
                parts.append("reste \(Duration.seconds(left).formatted(.time(pattern: .minuteSecond)))")
            }
        } else {
            parts.append(item.shortStatus)
        }
        if !item.isFinished, let source = item.current {
            let conversion = source.conversion.map { " à convertir en \($0.label)" } ?? ""
            parts.append("\(item.isExtendedSource ? "Version longue, " : "")\(source.file.fileExtension.uppercased())\(conversion) chez \(source.username)")
            if item.source > 0 { parts.append("source \(item.source + 1) sur \(item.sources.count)") }
        }
        return parts.joined(separator: " · ")
    }
}

private struct LogView: View {
    @Environment(AppModel.self) private var model
    @State private var problemsOnly = false

    var body: some View {
        let lines = model.log.lines.reversed().filter { !problemsOnly || $0.level != .info }
        VStack(spacing: 0) {
            HStack {
                Toggle("Problèmes seulement", isOn: $problemsOnly).toggleStyle(.checkbox)
                Spacer()
                Button("Copier") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.reversed().map(\.formatted).joined(separator: "\n"), forType: .string)
                }
                .disabled(lines.isEmpty)
                Menu("Fichiers") {
                    Button("Journal de CratePrep") { NSWorkspace.shared.activateFileViewerSelecting([model.log.fileURL]) }
                    Button("Journal de slskd") { NSWorkspace.shared.activateFileViewerSelecting([model.slskdManager.logURL]) }
                }
                .fixedSize()
                Button("Vider") { model.log.clear() }.disabled(model.log.lines.isEmpty)
            }
            .controlSize(.small).padding(.horizontal, 16).padding(.vertical, 8)
            List(Array(lines)) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(line.date, format: .dateTime.hour().minute().second()).foregroundStyle(.tertiary)
                    Text(line.text).foregroundStyle(color(line.level)).textSelection(.enabled)
                }
                .font(.callout.monospacedDigit())
                .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .overlay { if lines.isEmpty { ContentUnavailableView("Journal vide", systemImage: "doc.text") } }
        }
    }

    private func color(_ level: ActivityLog.Level) -> Color {
        switch level {
        case .info: .primary
        case .warning: .orange
        case .error: .red
        }
    }
}
