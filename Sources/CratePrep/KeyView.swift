import CratePrepCore
import SwiftUI

/// État des fichiers rangés et sauvegardes de la clé.
struct KeyView: View {
    static let selectionID = "key"

    @Environment(AppModel.self) private var model
    @State private var showsAdd = false
    @State private var toRemove: Backup?

    private struct Problem: Identifiable {
        var entry: TrackEntry
        var report: FileReport
        var playlist: Playlist
        var id: String { EntryKey(playlist: playlist.id, entry: entry.id).id }
    }

    var body: some View {
        let problems = model.playlists.flatMap { playlist in
            playlist.entries.compactMap { entry in
                entry.currentReport.flatMap { $0.hasProblem ? Problem(entry: entry, report: $0, playlist: playlist) : nil }
            }
        }
        List {
            Section {
                if model.backups.backups.isEmpty {
                    Text("Aucune sauvegarde. Choisis un dossier du Mac, un partage réseau ou une deuxième clé.").foregroundStyle(.secondary)
                }
                ForEach(model.backups.backups) { backup in
                    BackupRow(backup: backup) { toRemove = backup }
                }
            } header: {
                HStack {
                    Text("Sauvegardes")
                    Spacer()
                    Button("Ajouter…", systemImage: "plus") { showsAdd = true }.controlSize(.small)
                }
            } footer: {
                Text("La copie se fait à l'ouverture de l'app, quand la clé est branchée, puis après chaque rangement. Rien ne tourne quand l'app est fermée. Ce qui disparaît de la clé est gardé dans « \(FolderMirror.retiredFolder) ».")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                inspection(problems.count)
                ForEach(problems) { ProblemRow(entry: $0.entry, report: $0.report, playlist: $0.playlist) }
            } header: {
                Text("Contrôle des fichiers")
            }
        }
        .listStyle(.inset)
        .navigationTitle("Clé USB")
        .sheet(isPresented: $showsAdd) { BackupSheet() }
        .confirmationDialog("Arrêter cette sauvegarde ?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { backup in
            Button("Arrêter la sauvegarde", role: .destructive) { model.backups.remove(backup.id) }
        } message: { _ in
            Text("Les fichiers déjà copiés restent en place.")
        }
    }

    private func inspection(_ problems: Int) -> some View {
        let filed = model.playlists.flatMap(\.entries).filter(\.state.isFiled)
        let checked = filed.filter { $0.currentReport != nil }.count
        let left = model.inspectionQueue.count, total = model.inspectionTotal
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if left > 0 {
                    Text("Contrôle en cours : \(total - left) sur \(total)").monospacedDigit()
                    ProgressView(value: Double(total - left), total: Double(max(total, 1)))
                } else {
                    Text(checked == 0 ? "Aucun fichier contrôlé" : problems == 0 ? "Aucun problème trouvé" : "\(problems) fichier\(problems > 1 ? "s" : "") à revoir")
                    Text("\(checked) contrôlés sur \(filed.count) : fichiers abîmés, jaquettes manquantes, faux sans perte").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if left > 0 {
                Button("Arrêter") { model.stopInspection() }
            } else {
                Button("Tout contrôler") { model.inspectAll() }
                    .disabled(!model.playlists.contains { !model.isOffline($0) && $0.entries.contains(where: \.state.isFiled) })
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ProblemRow: View {
    @Environment(AppModel.self) private var model
    var entry: TrackEntry
    var report: FileReport
    var playlist: Playlist

    var body: some View {
        let isOffline = model.isOffline(playlist)
        HStack(spacing: 12) {
            Artwork(track: entry.track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(entry.track.title) · \(entry.track.artist)").lineLimit(1)
                Text(report.summary).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            Spacer()
            Group {
                if report.isDamaged || report.doubt != nil {
                    Button("Remplacer…") { model.manualSearch = ManualSearch(entry: entry, playlistID: playlist.id) }
                        .disabled(!model.settings.soulseek.enabled || entry.exclusion != nil)
                } else {
                    Button("Ajouter la jaquette") { model.rebuild(entry, in: playlist.id) }
                }
                Button("Garder tel quel") { model.acceptReport(entry, in: playlist.id) }
            }
            .controlSize(.small).disabled(isOffline)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Écouter un extrait") { model.listen(to: entry, in: playlist.id) }.disabled(isOffline)
            Button("Afficher dans le Finder") { model.reveal(entry, in: playlist.id) }.disabled(isOffline)
        }
    }
}

private struct BackupRow: View {
    @Environment(AppModel.self) private var model
    var backup: Backup
    var remove: () -> Void

    var body: some View {
        let phase = model.backups.phases[backup.id]
        HStack(spacing: 12) {
            Image(systemName: backup.remoteURL != nil ? "externaldrive.connected.to.line.below" : backup.target.volumePath == "/" ? "folder" : "externaldrive")
                .font(.title2).foregroundStyle(.secondary).frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(backup.source.volumeName) → \(backup.target.displayPath)").lineLimit(1).truncationMode(.middle)
                if case .running(let fraction, let name) = phase {
                    ProgressView(value: fraction)
                    Text(name.isEmpty ? "Comparaison…" : name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(status(phase)).font(.caption).foregroundStyle(isProblem(phase) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(3)
                }
            }
            Spacer()
            if case .finished(let result) = phase, result.suspicious > 0 {
                Button("Les retirer aussi") { model.backups.start(backup.id, allowsMassRemoval: true) }.controlSize(.small)
                    .help("Met ces fichiers dans « \(FolderMirror.retiredFolder) »")
            }
            Toggle("Automatique", isOn: Binding { backup.isAutomatic } set: { model.backups.setAutomatic($0, for: backup.id) })
                .toggleStyle(.checkbox).controlSize(.small)
            if model.backups.isRunning(backup.id) {
                Button("Arrêter") { model.backups.cancel(backup.id) }.controlSize(.small)
            } else {
                Button("Sauvegarder") { model.backups.start(backup.id) }.controlSize(.small)
            }
            Button("Retirer", systemImage: "minus.circle", action: remove).labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func isProblem(_ phase: BackupCenter.Phase?) -> Bool {
        switch phase {
        case .failed: true
        case .finished(let result): result.suspicious > 0
        default: false
        }
    }

    private func status(_ phase: BackupCenter.Phase?) -> String {
        let last = backup.lastSuccess.map { "Dernière sauvegarde \($0.formatted(.relative(presentation: .named)))" } ?? "Jamais sauvegardée"
        switch phase {
        case .waiting: return "En attente"
        case .connecting: return "Connexion au partage…"
        case .failed(let message): return "\(message) \(last)"
        case .finished(let result):
            if result.suspicious > 0 { return "\(result.suspicious) fichiers ont disparu de la clé. Ils restent dans la sauvegarde." }
            if result.copied + result.retired == 0 { return "À jour · \(last)" }
            var text = "\(result.copied) fichiers copiés (\(result.bytes.formatted(.byteCount(style: .file))))"
            if result.retired > 0 { text += ", \(result.retired) mis de côté" }
            return text
        case .running, nil: return last
        }
    }
}

/// Choix de la clé à sauvegarder et de l'endroit où la copier.
private struct BackupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var source: ExternalVolume?
    @State private var target: URL?

    var body: some View {
        let others = model.volumes.filter { $0 != source }
        VStack(alignment: .leading, spacing: 16) {
            Text("Nouvelle sauvegarde").font(.title2.bold())
            Form {
                Picker("Clé à copier", selection: $source) {
                    if model.volumes.isEmpty { Text("Aucune clé branchée").tag(ExternalVolume?.none) }
                    ForEach(model.volumes) { Text($0.name).tag(Optional($0)) }
                }
                LabeledContent("Copier vers") {
                    Menu(target.map(label) ?? "Choisir…") {
                        ForEach(others) { volume in
                            Button("Clé \(volume.name)", systemImage: "externaldrive") { target = volume.url }
                        }
                        Button("Dossier du Mac ou partage réseau…", systemImage: "folder") {
                            let panel = AppModel.folderPanel(message: "Où garder la copie de la clé ?")
                            if panel.runModal() == .OK, let url = panel.url, let source {
                                // La copie a son propre dossier, sans se mélanger au reste.
                                target = url.lastPathComponent == source.name ? url : url.appendingPathComponent(source.name, isDirectory: true)
                            }
                        }
                    }
                    .disabled(source == nil)
                }
            }
            Text("Toute la clé est copiée, base rekordbox comprise. Sur une deuxième clé, les fichiers déjà présents ne sont pas effacés.")
                .font(.callout).foregroundStyle(.secondary)
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Ajouter", action: submit).keyboardShortcut(.defaultAction)
                    .disabled(source == nil || target == nil || problem != nil)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear { source = model.volumes.first { volume in model.playlists.contains { $0.destination?.volumeName == volume.name } } ?? model.volumes.first }
        .onChange(of: source) { target = nil }
    }

    private var problem: String? {
        guard let source, let target else { return nil }
        return Backup.overlap(source.url, target) ? "La copie ne peut pas être sur la clé elle-même." : nil
    }

    private func label(_ url: URL) -> String { Destination(folder: url)?.displayPath ?? url.path }

    private func submit() {
        guard let source, let target, let from = Destination(folder: source.url), let to = Destination(folder: target) else { return }
        // Le dossier de la copie n'existe pas encore : le partage se lit sur son parent.
        let remote = Backup.remoteURL(of: URL(fileURLWithPath: to.volumePath))
        model.backups.add(Backup(source: from, target: to, remoteURL: remote))
        dismiss()
    }
}

extension FileReport {
    var summary: String {
        if isDamaged { return "Fichier abîmé ou incomplet" }
        var parts: [String] = []
        if let doubt { parts.append("Faux sans perte probable, \(doubt)") }
        if !hasCover { parts.append("Jaquette manquante") }
        return parts.joined(separator: " · ")
    }
}
