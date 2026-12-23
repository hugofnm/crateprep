import CratePrepCore
import SwiftUI

private enum Filter: CaseIterable {
    case all, missing, review, done

    func label(_ tally: Tally) -> String {
        switch self {
        case .all: "Tous  \(tally.total)"
        case .missing: "Manquants  \(tally.missing)"
        case .review: "À vérifier  \(tally.review)"
        case .done: "Rangés  \(tally.done)"
        }
    }

    func includes(_ state: TrackState) -> Bool {
        switch (self, state) {
        case (.all, _), (.missing, .missing), (.review, .review), (.review, .failed), (.done, .done): true
        default: false
        }
    }
}

struct PlaylistView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = Filter.all
    @State private var search = ""
    var playlist: Playlist

    var body: some View {
        let tally = Tally(playlist)
        let rows = playlist.entries.enumerated().filter { _, entry in
            filter.includes(entry.state) && (search.isEmpty
                || "\(entry.track.title) \(entry.track.artist)".localizedStandardContains(search))
        }
        VStack(spacing: 0) {
            header(tally)
            Divider()
            List(rows, id: \.element.id) { index, entry in
                TrackRow(number: index + 1, entry: entry, playlist: playlist)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(search.isEmpty ? "Rien ici" : "Aucun résultat", systemImage: "music.note")
                }
            }
        }
        .navigationTitle(playlist.name)
        .searchable(text: $search, prompt: "Titre ou artiste")
        .toolbar {
            Button("Actualiser", systemImage: "arrow.clockwise") { Task { await model.refresh(playlist.id) } }
                .help("Relit la playlist sur Apple Music et cherche à nouveau les fichiers")
                .keyboardShortcut("r")
                .disabled(model.refreshing.contains(playlist.id))
        }
    }

    private func header(_ tally: Tally) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Artwork(track: playlist.entries.first?.track, size: 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text(playlist.name).font(.title.bold()).lineLimit(2)
                    Text(summary(tally)).foregroundStyle(.secondary)
                    ProgressView(value: Double(tally.done), total: Double(max(tally.total, 1)))
                        .accessibilityLabel("Morceaux rangés")
                }
            }
            HStack(spacing: 10) {
                folderChip(icon: "tray.and.arrow.down", title: "Récupère depuis",
                           value: URL(fileURLWithPath: model.settings.inbox).lastPathComponent)
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                destinationMenu
                Spacer()
                if model.isScanning { ProgressView().controlSize(.small).help("Recherche des fichiers…") }
            }
            if model.inboxUnreadable {
                notice("CratePrep ne peut pas lire le dossier surveillé. Autorise l'accès dans Réglages Système › Confidentialité et sécurité › Fichiers et dossiers, ou choisis-en un autre dans les réglages de l'app.")
            }
            if let announced = playlist.announcedCount, announced > tally.total {
                notice("Apple Music annonce \(announced) titres, mais sa page n'en donne que \(tally.total) (clips vidéo ou titres indisponibles exclus).")
            }
            HStack {
                Picker("Filtre", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.label(tally)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if model.settings.soulseek.enabled && tally.missing > 0 {
                    Button("Tout télécharger", systemImage: "arrow.down.circle") {
                        model.downloadAllMissing(in: playlist.id)
                    }
                    .help("Télécharger tous les morceaux manquants via Soulseek")
                    .controlSize(.small)
                }
            }
        }
        .padding(20)
    }

    private func summary(_ tally: Tally) -> String {
        var parts = ["\(tally.done) sur \(tally.total) rangés"]
        if tally.active > 0 { parts.append("\(tally.active) en attente") }
        if let curator = playlist.curator { parts.append("par \(curator)") }
        return parts.joined(separator: " · ")
    }

    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func folderChip(icon: String, title: String, value: String, prominent: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(prominent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .overlay { if prominent { RoundedRectangle(cornerRadius: 10).strokeBorder(.tint) } }
    }

    private var destinationMenu: some View {
        Menu {
            ForEach(model.volumes) { volume in
                let folder = model.suggestedFolder(on: volume, for: playlist)
                Button("\(volume.name) › \(folder.lastPathComponent)", systemImage: "externaldrive") {
                    model.setDestination(folder, for: playlist.id)
                }
            }
            Button("Choisir un dossier…", systemImage: "folder") { model.chooseDestination(for: playlist) }
            if let folder = playlist.destination?.resolve(), FileManager.default.fileExists(atPath: folder.path) {
                Divider()
                Button("Afficher dans le Finder") { NSWorkspace.shared.open(folder) }
            }
        } label: {
            if let destination = playlist.destination {
                let connected = destination.resolve() != nil
                folderChip(icon: connected ? "externaldrive.fill" : "externaldrive.badge.xmark",
                           title: connected ? "Range dans" : "En attente de la clé", value: destination.displayPath)
            } else {
                folderChip(icon: "externaldrive.badge.plus", title: "Range dans", value: "Choisir le dossier…", prominent: true)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
    }
}

private struct TrackRow: View {
    @Environment(AppModel.self) private var model
    @State private var isTargeted = false
    var number: Int
    var entry: TrackEntry
    var playlist: Playlist

    var body: some View {
        HStack(spacing: 12) {
            Text("\(number)").monospacedDigit().foregroundStyle(.tertiary).frame(width: 30, alignment: .trailing)
            Artwork(track: entry.track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.track.title).lineLimit(1)
                Text(entry.track.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                detail
            }
            Spacer(minLength: 12)
            status
            if let duration = entry.track.duration {
                Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .background { if isTargeted { RoundedRectangle(cornerRadius: 8).fill(.tint.opacity(0.18)) } }
        .contentShape(.rect)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            model.assign(url, to: entry, in: playlist.id)
            return true
        } isTargeted: { isTargeted = $0 }
        .contextMenu {
            if canAssign { Button("Choisir le fichier…") { model.chooseFile(for: entry, in: playlist.id) } }
            if entry.state != .missing { Button("Afficher dans le Finder") { model.reveal(entry, in: playlist.id) } }
        }
    }

    private var canAssign: Bool {
        switch entry.state {
        case .done, .processing: false
        default: true
        }
    }

    @ViewBuilder private var detail: some View {
        switch entry.state {
        case .review(let path, _, let reason):
            Text("\(reason) · \((path as NSString).lastPathComponent)").font(.caption).foregroundStyle(.orange).lineLimit(1).help(path)
        case .failed(let path, _, let message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2).help(path)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var status: some View {
        switch entry.state {
        case .missing:
            if let progress = model.downloading[entry.id] {
                DownloadStatusView(progress: progress) { model.cancelDownload(entry.id) }
            } else if model.settings.soulseek.enabled {
                HStack(spacing: 6) {
                    Text("Manquant").font(.callout).foregroundStyle(.tertiary)
                    Button("Chercher", systemImage: "arrow.down.circle") {
                        model.downloadTrack(entry, in: playlist.id)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Télécharger via Soulseek")
                }
            } else {
                Text("Manquant").font(.callout).foregroundStyle(.tertiary)
            }
        case .review:
            HStack(spacing: 6) {
                Button("Non") { model.reject(entry, in: playlist.id) }
                Button("C'est le bon") { model.accept(entry, in: playlist.id) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        case .ready:
            Label(playlist.destination == nil ? "Trouvé" : "En attente", systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case .processing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Rangement…").font(.callout).foregroundStyle(.secondary)
            }
        case .done:
            Label("Rangé", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
        case .failed:
            HStack(spacing: 6) {
                Button("Ignorer ce fichier") { model.reject(entry, in: playlist.id) }
                Button("Réessayer") { model.retry(entry, in: playlist.id) }
            }
            .controlSize(.small)
        }
    }
}

private struct DownloadStatusView: View {
    var progress: DownloadProgress
    var cancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            switch progress.status {
            case .searching:
                ProgressView().controlSize(.small)
                Text("Recherche…").font(.callout).foregroundStyle(.orange)
            case .downloading:
                ProgressView().controlSize(.small)
                Text("Téléchargement…").font(.callout).foregroundStyle(.blue)
            case .waiting:
                Image(systemName: "arrow.down.circle").foregroundStyle(.blue)
                Text("En file d'attente").font(.callout).foregroundStyle(.secondary)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
                Text(message).font(.callout).foregroundStyle(.red).lineLimit(1)
            }
            Button("Annuler", systemImage: "xmark.circle") { cancel() }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
        }
    }
}
