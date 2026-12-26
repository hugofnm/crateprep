import CratePrepCore
import SwiftUI

private enum Filter: CaseIterable {
    case all, missing, review, done, duplicates, excluded

    func label(_ tally: Tally) -> String {
        switch self {
        case .all: "Tous  \(tally.total)"
        case .missing: "Manquants  \(tally.missing)"
        case .review: "À vérifier  \(tally.review)"
        case .done: "Rangés  \(tally.done)"
        case .duplicates: "Doublons ?  \(tally.doubts)"
        case .excluded: "Écartés  \(tally.excluded)"
        }
    }

    func includes(_ entry: TrackEntry, isHeld: Bool) -> Bool {
        let state = entry.state
        if entry.exclusion != nil, !state.isFiled { return self == .all || self == .excluded }
        // Un morceau en pause n'est ni manquant ni à vérifier : il attend un choix.
        if isHeld, self != .all, !state.isFiled { return false }
        return switch (self, state) {
        case (.all, _), (.missing, .missing), (.review, .review), (.review, .failed), (.done, .done): true
        default: false
        }
    }
}

struct PlaylistView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = Filter.all
    @State private var search = ""
    /// Morceaux cochés pour le téléchargement.
    @State private var checked: Set<String> = []
    @State private var confirmsLostKey = false
    var playlist: Playlist

    var body: some View {
        let tally = Tally(playlist), held = playlist.heldIDs, isOffline = model.isOffline(playlist)
        let newIDs = model.syncReports[playlist.id]?.newIDs ?? []
        let rows = playlist.entries.enumerated().filter { _, entry in
            filter.includes(entry, isHeld: held.contains(entry.id)) && (search.isEmpty
                || "\(entry.track.title) \(entry.track.artist)".localizedStandardContains(search))
        }
        VStack(spacing: 0) {
            header(tally, visible: rows.map(\.element), isOffline: isOffline)
            Divider()
            if filter == .duplicates {
                DuplicatesView(playlist: playlist)
            } else {
                List(rows, id: \.element.id) { index, entry in
                    TrackRow(number: index + 1, entry: entry, playlist: playlist, isNew: newIDs.contains(entry.id),
                             isHeld: held.contains(entry.id), isOffline: isOffline, showDoubt: { filter = .duplicates },
                             check: showsChecks(tally) ? check(for: entry) : nil, canCheck: canDownload(entry, held: held))
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .overlay {
                    if rows.isEmpty {
                        ContentUnavailableView(search.isEmpty ? "Rien ici" : "Aucun résultat", systemImage: "music.note")
                    }
                }
            }
        }
        .navigationTitle(playlist.name)
        .searchable(text: $search, prompt: "Titre ou artiste")
        .confirmationDialog("Utiliser une autre clé pour « \(playlist.name) » ?", isPresented: $confirmsLostKey) {
            Button("Choisir un autre dossier…") { model.chooseDestination(for: playlist, keyIsLost: true) }
        } message: {
            Text("Les morceaux rangés sur l'ancienne clé seront à récupérer de nouveau. Si tu as une sauvegarde, copie-la d'abord sur la nouvelle clé : ils y seront reconnus.")
        }
        .toolbar {
            Button("Synchroniser", systemImage: "arrow.triangle.2.circlepath") { Task { await model.refresh(playlist.id) } }
                .labelStyle(.titleAndIcon)
                .help("Récupère les morceaux ajoutés depuis la dernière fois et cherche à nouveau les fichiers")
                .keyboardShortcut("r")
                .disabled(isOffline || model.refreshing.contains(playlist.id))
        }
    }

    private func showsChecks(_ tally: Tally) -> Bool { model.settings.soulseek.enabled && tally.missing > 0 }

    private func canDownload(_ entry: TrackEntry, held: Set<String>) -> Bool {
        entry.exclusion == nil && entry.state == .missing && model.downloads[entry.id]?.isFinished != false && !held.contains(entry.id)
    }

    private func check(for entry: TrackEntry) -> Binding<Bool> {
        Binding {
            checked.contains(entry.id) && canDownload(entry, held: playlist.heldIDs)
        } set: { on in
            if on { checked.insert(entry.id) } else { checked.remove(entry.id) }
        }
    }

    private func downloadBar(visible: [TrackEntry]) -> some View {
        let held = playlist.heldIDs
        let available = visible.filter { canDownload($0, held: held) }
        let chosen = playlist.entries.filter { checked.contains($0.id) && canDownload($0, held: held) }
        return HStack {
            Toggle("Tout sélectionner", isOn: Binding {
                !available.isEmpty && available.allSatisfy { checked.contains($0.id) }
            } set: { on in
                if on { checked.formUnion(available.map(\.id)) } else { checked.subtract(available.map(\.id)) }
            })
            .toggleStyle(.checkbox)
            .disabled(available.isEmpty)
            .help("Coche les morceaux manquants affichés")
            Spacer()
            BlacklistMenu(playlist: playlist) {
                model.blacklist(chosen, onlyIn: $0)
                checked = []
            }
            .fixedSize()
            .disabled(chosen.isEmpty)
            .help("Ne plus télécharger les morceaux cochés")
            Button(chosen.isEmpty ? "Télécharger la sélection" : "Télécharger la sélection (\(chosen.count))",
                   systemImage: "arrow.down.circle") {
                for entry in chosen { model.downloadTrack(entry, in: playlist.id) }
                checked = []
            }
            .disabled(chosen.isEmpty || model.slskdStatus != .running)
            .help(model.slskdStatus == .running ? "Télécharger les morceaux cochés via Soulseek"
                : "Soulseek n'est pas connecté : vérifie les réglages")
        }
    }

    private func header(_ tally: Tally, visible: [TrackEntry], isOffline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Artwork(track: playlist.entries.first?.track, size: 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text(playlist.name).font(.title.bold()).lineLimit(2)
                    Text(summary(tally)).foregroundStyle(.secondary)
                    ProgressView(value: Double(tally.done), total: Double(max(tally.wanted, 1)))
                        .accessibilityLabel("Morceaux rangés")
                    if let status = syncStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                }
            }
            HStack(spacing: 10) {
                folderChip(icon: "tray.and.arrow.down", title: "Récupère depuis",
                           value: URL(fileURLWithPath: model.settings.inbox).lastPathComponent)
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                destinationMenu.disabled(isOffline)
                Toggle("Versions longues", isOn: Binding { playlist.prefersExtended == true } set: { model.setPrefersExtended($0, for: playlist.id) })
                    .toggleStyle(.checkbox)
                    .help("Cherche d'abord la version « extended » de chaque morceau, puis la version normale")
                Spacer()
                if model.isScanning { ProgressView().controlSize(.small).help("Recherche des fichiers…") }
            }
            if !isOffline { RekordboxBar(playlist: playlist) }
            if isOffline, !model.deniedIDs.contains(playlist.id), let destination = playlist.destination {
                HStack {
                    Label("Hors ligne : « \(destination.volumeName) » n'est pas branchée. Tu peux chercher et télécharger, tout sera rangé à son retour.",
                          systemImage: "externaldrive.badge.xmark").font(.callout).foregroundStyle(.orange).lineLimit(3)
                    Button("Clé perdue ?") { confirmsLostKey = true }.controlSize(.small)
                }
            }
            if model.deniedIDs.contains(playlist.id) {
                notice("macOS empêche CratePrep de lire cette clé. Autorise l'accès dans Réglages Système › Confidentialité et sécurité › Fichiers et dossiers.")
            } else if tally.missing + tally.active > 0, playlist.destination != nil, !isOffline {
                let isShort = model.isShortOfSpace(playlist)
                Label("\(model.spaceSummary(for: [playlist]))\(isShort ? ". La clé sera trop petite." : "")",
                      systemImage: isShort ? "exclamationmark.triangle" : "internaldrive")
                    .font(.caption).foregroundStyle(isShort ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(2)
                    .help(isShort ? "Toutes les playlists de cette clé sont comptées" : "Estimation d'après la durée des morceaux")
            }
            if let sources = playlist.sources { SourcesBar(playlist: playlist, sources: sources) }
            ForEach(model.syncReports[playlist.id]?.failures ?? [], id: \.self) { notice("Synchronisation impossible. \($0)") }
            if tally.doubts > 0, filter != .duplicates {
                HStack {
                    notice("\(tally.doubts) morceau\(tally.doubts > 1 ? "x" : "") en pause : peut-être des doublons. Tranche avant de télécharger.")
                    Button("Vérifier") { filter = .duplicates }.controlSize(.small)
                }
            }
            if model.inboxUnreadable {
                notice("CratePrep ne peut pas lire le dossier surveillé. Autorise l'accès dans Réglages Système › Confidentialité et sécurité › Fichiers et dossiers, ou choisis-en un autre dans les réglages de l'app.")
            }
            ForEach(truncated, id: \.self) { notice($0) }
            Picker("Filtre", selection: $filter) {
                ForEach(Filter.allCases.filter { ($0 != .duplicates || playlist.isMaster) && ($0 != .excluded || tally.excluded > 0 || filter == .excluded) }, id: \.self) { Text($0.label(tally)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if showsChecks(tally), filter != .duplicates { downloadBar(visible: visible) }
        }
        .padding(20)
    }

    private var syncStatus: String? {
        if model.refreshing.contains(playlist.id) { return "Synchronisation…" }
        guard let date = playlist.lastSync else { return nil }
        let when = "Synchronisée \(date.formatted(.relative(presentation: .named)))"
        return model.syncReports[playlist.id].map { "\(when) · \($0.summary)" } ?? when
    }

    /// Un message par playlist que son service ne montre pas en entier.
    private var truncated: [String] {
        let lists = playlist.sources?.map { (name: "« \($0.name) »", url: Optional($0.url), announced: $0.announcedCount, count: $0.tracks.count) }
            ?? [(name: "cette playlist", url: playlist.url, announced: playlist.announcedCount, count: playlist.entries.count)]
        return lists.compactMap { list in
            guard let announced = list.announced, announced > list.count, let service = MusicService(host: list.url?.host()) else { return nil }
            if service == .spotify {
                return "Spotify ne montre publiquement que les 100 premiers titres : \(list.count) lus sur \(announced) pour \(list.name). Répartis-la en playlists de 100 titres et réunis-les dans une master playlist."
            }
            return "\(service.label) annonce \(announced) titres pour \(list.name), mais n'en donne que \(list.count) (clips vidéo ou titres indisponibles exclus)."
        }
    }

    private func summary(_ tally: Tally) -> String {
        var parts = ["\(tally.done) sur \(tally.wanted) rangés"]
        if tally.excluded > 0 { parts.append("\(tally.excluded) écarté\(tally.excluded > 1 ? "s" : "")") }
        if tally.active > 0 { parts.append("\(tally.active) en attente") }
        if let curator = playlist.curator { parts.append("par \(curator)") }
        return parts.joined(separator: " · ")
    }

    private func notice(_ text: String) -> some View {
        // Pas de `fixedSize` : mesuré à la largeur minimale, le texte ferait déborder toute la fenêtre.
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
            .lineLimit(4).help(text)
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
    var isNew: Bool
    var isHeld: Bool
    /// La clé est débranchée : le fichier rangé est hors d'atteinte.
    var isOffline: Bool
    var showDoubt: () -> Void
    /// Absent quand il n'y a rien à télécharger dans la playlist.
    var check: Binding<Bool>?
    var canCheck: Bool

    var body: some View {
        HStack(spacing: 12) {
            if let check {
                // Reste invisible sur les autres lignes, pour garder les colonnes alignées.
                Toggle("Sélectionner \(entry.track.title)", isOn: check)
                    .toggleStyle(.checkbox).labelsHidden()
                    .opacity(canCheck ? 1 : 0).disabled(!canCheck).accessibilityHidden(!canCheck)
            }
            Text("\(number)").monospacedDigit().foregroundStyle(.tertiary).frame(width: 30, alignment: .trailing)
            Artwork(track: entry.track, size: 40).opacity(isExcluded || isUnreachable ? 0.4 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.track.title).lineLimit(1).foregroundStyle(isExcluded || isUnreachable ? .secondary : .primary)
                    if entry.isLossless { LosslessIcon() }
                    if entry.isExtended == true { Text("Extended").font(.caption2).foregroundStyle(.secondary) }
                    if isNew, !isExcluded {
                        Text("Nouveau").font(.caption2.bold()).foregroundStyle(.tint)
                            .padding(.horizontal, 6).padding(.vertical, 1).background(.tint.opacity(0.15), in: .capsule)
                    }
                }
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
            if canAssign, model.settings.soulseek.enabled, !isHeld { Button("Recherche manuelle…") { openSearch() } }
            if canAssign { Button("Choisir le fichier…") { model.chooseFile(for: entry, in: playlist.id) } }
            if entry.state != .missing {
                Button(isPlaying ? "Arrêter l'extrait" : "Écouter un extrait") { model.listen(to: entry, in: playlist.id) }.disabled(isUnreachable)
                Button("Afficher dans le Finder") { model.reveal(entry, in: playlist.id) }.disabled(isUnreachable)
            }
            if entry.state.isFiled, entry.exclusion == nil {
                if model.settings.soulseek.enabled { Button("Remplacer par un autre fichier…") { openSearch() }.disabled(isOffline) }
                Button("Refaire le fichier (format, tags, jaquette)") { model.rebuild(entry, in: playlist.id) }.disabled(isOffline)
            }
            Divider()
            switch entry.exclusion {
            case .blacklisted, .blacklistedHere: Button("Retirer de la liste noire") { restore() }
            case .elsewhere: Button("Ranger ici aussi") { restore() }
            case nil: EmptyView()
            }
            if entry.exclusion != .blacklisted, entry.exclusion != .blacklistedHere {
                BlacklistMenu(playlist: playlist) { model.blacklist([entry], onlyIn: $0) }
            }
        }
    }

    private func openSearch() { model.manualSearch = ManualSearch(entry: entry, playlistID: playlist.id) }

    private func restore() {
        switch entry.exclusion {
        case .blacklisted: model.unblacklist(entry.track, alsoKnownAs: entry.songIDs)
        case .blacklistedHere: model.unblacklist(entry.track, alsoKnownAs: entry.songIDs, onlyIn: playlist.id)
        case .elsewhere: model.allowCopy(entry, in: playlist.id)
        case nil: break
        }
    }

    private var isUnreachable: Bool { isOffline && entry.state.isFiled }

    private var isPlaying: Bool { model.preview.playing == EntryKey(playlist: playlist.id, entry: entry.id).id }

    private var isRefused: Bool { entry.exclusion == .blacklisted || entry.exclusion == .blacklistedHere }

    private var isExcluded: Bool { entry.exclusion != nil && !entry.state.isFiled }

    private var canAssign: Bool {
        if entry.exclusion != nil { return false }
        return switch entry.state {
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
        if isExcluded, let exclusion = entry.exclusion {
            HStack(spacing: 8) {
                switch exclusion {
                case .blacklisted: Label("Liste noire", systemImage: "nosign").foregroundStyle(.secondary)
                case .blacklistedHere: Label("Liste noire de cette playlist", systemImage: "nosign").foregroundStyle(.secondary)
                case .elsewhere(let name): Label("Dans \(name)", systemImage: "square.on.square").foregroundStyle(.secondary).lineLimit(1)
                }
                Button(isRefused ? "Rétablir" : "Ranger ici aussi") { restore() }.controlSize(.small)
            }
            .font(.callout)
        } else if isHeld, !entry.state.isFiled {
            Button("Doublon ?", systemImage: "square.on.square") { showDoubt() }
                .controlSize(.small).help("En pause : dis d'abord si c'est un doublon")
        } else {
            stateView
        }
    }

    private var searchButton: some View {
        Button("Recherche manuelle", systemImage: "magnifyingglass", action: openSearch)
            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Choisir soi-même un fichier sur Soulseek")
    }

    private func downloadView(_ item: DownloadItem) -> some View {
        HStack(spacing: 6) {
            DownloadStatusView(item: item) { model.cancelDownload(entry.id) } retry: { model.downloads.retry(entry.id) }
            if item.failure != nil { searchButton }
        }
    }

    @ViewBuilder private var stateView: some View {
        switch entry.state {
        case .missing:
            if let item = model.downloads[entry.id] {
                downloadView(item)
            } else if model.settings.soulseek.enabled {
                HStack(spacing: 6) {
                    Text("Manquant").font(.callout).foregroundStyle(.tertiary)
                    Button("Chercher", systemImage: "arrow.down.circle") {
                        model.downloadTrack(entry, in: playlist.id)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Télécharger via Soulseek")
                    searchButton
                    BlacklistMenu(playlist: playlist) { model.blacklist([entry], onlyIn: $0) }
                        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Ne plus télécharger ce morceau")
                }
            } else {
                Text("Manquant").font(.callout).foregroundStyle(.tertiary)
            }
        case .review:
            HStack(spacing: 6) {
                Button(isPlaying ? "Arrêter" : "Écouter", systemImage: isPlaying ? "stop.fill" : "play.fill") { model.listen(to: entry, in: playlist.id) }
                    .labelStyle(.iconOnly).help("Écouter un extrait de 30 secondes")
                Button("Non") { model.reject(entry, in: playlist.id) }
                    .help(model.settings.soulseek.blocksFakeSenders ? entry.fake.map { "Bloque aussi \($0.username)" } ?? "" : "")
                Button("C'est le bon") { model.accept(entry, in: playlist.id) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        case .ready:
            Label(playlist.destination == nil ? "Trouvé" : isOffline ? "Attend la clé" : "En attente", systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case .processing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Rangement…").font(.callout).foregroundStyle(.secondary)
            }
        case .done:
            if entry.replaces != nil, let item = model.downloads[entry.id], item.phase != .done {
                downloadView(item).help("Remplacement en cours")
            } else if let report = entry.currentReport, report.hasProblem {
                Label("À revoir", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).help(report.summary)
            } else {
                Label("Rangé", systemImage: "checkmark.circle.fill").font(.callout)
                    .foregroundStyle(isOffline ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.green))
            }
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
    var item: DownloadItem
    var cancel: () -> Void
    var retry: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if item.phase == .downloading {
                ProgressView(value: item.fraction).frame(width: 70)
                Text(item.fraction, format: .percent.precision(.fractionLength(0))).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Text(item.shortStatus).font(.callout).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(item.failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .frame(maxWidth: 240, alignment: .trailing).help(item.shortStatus)
            }
            if item.failure != nil {
                Button("Réessayer", systemImage: "arrow.clockwise", action: retry).labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            Button(item.isFinished ? "Fermer" : "Annuler", systemImage: "xmark.circle", action: cancel)
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
        }
    }
}

/// Refuse des morceaux partout, ou dans une seule playlist (dont l'identifiant est alors donné).
private struct BlacklistMenu: View {
    var playlist: Playlist
    var refuse: (String?) -> Void

    var body: some View {
        Menu("Liste noire", systemImage: "nosign") {
            Button("Dans toutes les playlists") { refuse(nil) }
            Button("Seulement dans « \(playlist.name) »") { refuse(playlist.id) }
        }
    }
}
