import CratePrepCore
import SwiftUI

/// État des fichiers rangés et sauvegardes de la clé.
struct KeyView: View {
    static let selectionID = "key"

    @Environment(AppModel.self) private var model
    @State private var showsAdd = false
    @State private var toRemove: Backup?
    @State private var toRestore: Backup?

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
            if model.volumes.isEmpty { Section { Text("Aucune clé branchée").foregroundStyle(.secondary) } }
            ForEach(model.volumes) { KeySection(volume: $0, isReadOnly: false) }
            ForEach(model.readOnlyVolumes) { KeySection(volume: $0, isReadOnly: true) }
            Section {
                if model.backups.backups.isEmpty {
                    Text("Aucune sauvegarde. Choisis un dossier du Mac, un partage réseau ou une deuxième clé.").foregroundStyle(.secondary)
                }
                ForEach(model.backups.backups) { backup in
                    BackupRow(backup: backup) { toRemove = backup } restore: { toRestore = backup }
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
        .sheet(item: $toRestore) { RestoreSheet(backup: $0) }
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
                    Text("\(checked) contrôlés sur \(filed.count) : fichiers abîmés, jaquettes manquantes, faux sans perte, longs silences").font(.caption).foregroundStyle(.secondary)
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
                if report.isDamaged || report.doubt != nil || report.hasCover {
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
    var restore: () -> Void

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
                Button("Restaurer…", action: restore).controlSize(.small).disabled(backup.lastSuccess == nil)
                    .help("Recrée la clé à partir de cette sauvegarde")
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

/// L'espace d'une clé, ce qu'il reste à régler avant de l'emporter, son éjection et son formatage.
private struct KeySection: View {
    /// Ce qui oblige à mesurer à nouveau.
    private struct Snapshot: Hashable { var url: URL, filed: Int, mounts: Int, isBusy: Bool }

    @Environment(AppModel.self) private var model
    @State private var usage: KeyUsage?
    @State private var disk: KeyDisk?
    @State private var isMeasuring = false
    @State private var needsMeasure = false
    @State private var showsFormat = false
    @State private var showsRename = false
    var volume: ExternalVolume
    var isReadOnly: Bool

    var body: some View {
        let playlists = model.playlists(on: volume)
        let snapshot = Snapshot(url: volume.url, filed: playlists.reduce(0) { $0 + Tally($1).done }, mounts: model.mountRevision, isBusy: model.isBusy(volume))
        // Une image disque en lecture seule, un installateur par exemple, n'a rien à faire ici.
        if !isReadOnly || disk?.isErasable == true { section(playlists).task(id: snapshot) { await measure() } } else { Color.clear.frame(height: 0).task { await measure() } }
    }

    /// Une seule lecture à la fois : elle peut attendre longtemps que l'accès à la clé soit autorisé.
    private func measure() async {
        guard !isMeasuring else {
            needsMeasure = true
            return
        }
        isMeasuring = true
        defer { isMeasuring = false }
        repeat {
            needsMeasure = false
            let url = volume.url
            disk = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async { done.resume(returning: KeyDisk(volume: url)) }
            }
            if !isReadOnly, let new = await model.usage(of: volume) { usage = new }
        } while needsMeasure
    }

    private var facts: String {
        if usage == nil, disk == nil { return "Lecture de la clé… macOS peut demander l'autorisation d'y accéder." }
        var parts: [String] = []
        if let usage { parts.append("\(StorageBar.size(usage.total - usage.free)) utilisés sur \(StorageBar.size(usage.total))") }
        if let disk { parts.append(disk.fileSystem.replacingOccurrences(of: "MS-DOS ", with: "")) }
        return parts.joined(separator: " · ")
    }

    private func section(_ playlists: [Playlist]) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.fill").font(.title).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(volume.name).font(.headline)
                        Text(facts).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if let usage { StorageBar(usage: usage) }
                if let disk, !disk.isCompatible {
                    Label(isReadOnly ? "macOS ne peut pas écrire sur cette clé." : "Certaines platines ne liront pas cette clé : le FAT32 avec une table MBR passe partout.",
                          systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 6)
            ForEach(playlists.isEmpty ? [] : KeyCheck(volume, model).lines) { line in
                HStack(spacing: 10) {
                    Image(systemName: line.level == .good ? "checkmark.circle.fill" : line.level == .info ? "info.circle" : "exclamationmark.triangle.fill")
                        .foregroundStyle(line.level == .good ? .green : line.level == .info ? .secondary : .orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(line.text)
                        if let detail = line.detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle) }
                    }
                }
                .padding(.vertical, 1)
            }
            HStack {
                if let step = model.formatting == volume.id ? "Formatage…" : model.preparation {
                    ProgressView().controlSize(.small)
                    Text(step).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Renommer…") { showsRename = true }
                    .disabled(isReadOnly || disk == nil || model.isBusy(volume))
                Button("Formater…") { showsFormat = true }
                    .disabled(disk?.isErasable != true || model.isBusy(volume))
                    .help("Efface la clé et la prépare en FAT32 pour tes playlists")
                if !playlists.isEmpty {
                    Button("Tout vérifier et sauvegarder") { Task { await model.prepare(volume) } }.disabled(model.preparation != nil || model.formatting != nil)
                }
                Button("Éjecter", systemImage: "eject") { Task { await model.eject(volume) } }
                    .disabled(model.isBusy(volume))
                    .help(model.isBusy(volume) ? "Un rangement, un contrôle ou une sauvegarde est en cours" : "Éjecte la clé")
            }
            .padding(.vertical, 4)
        } header: {
            Text(playlists.isEmpty ? "Clé branchée" : "Prête à jouer ?")
        }
        .sheet(isPresented: $showsRename) { if let disk { RenameSheet(volume: volume, disk: disk) } }
        .sheet(isPresented: $showsFormat) { if let disk { FormatSheet(volume: volume, disk: disk) } }
    }
}

/// Choix de la clé à recréer.
private struct RestoreSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var target: ExternalVolume?
    var backup: Backup

    var body: some View {
        let copy = backup.resolveTarget()
        let volumes = model.volumes.filter { volume in copy.map { !Backup.overlap($0, volume.url) } ?? true }
        VStack(alignment: .leading, spacing: 16) {
            Text("Restaurer « \(backup.source.volumeName) »").font(.title2.bold())
            Picker("Copier sur la clé", selection: $target) {
                Text(volumes.isEmpty ? "Aucune clé branchée" : "Choisir…").tag(ExternalVolume?.none)
                ForEach(volumes) { Text($0.name).tag(Optional($0)) }
            }
            Text("Tout le contenu de la sauvegarde y est copié. Rien n'est effacé : un fichier différent portant le même nom va dans « \(FolderMirror.retiredFolder) ». Tes playlists et la sauvegarde utiliseront ensuite cette clé.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restaurer") {
                    if let target, let key = Destination(folder: target.url) { model.backups.restore(backup.id, to: key) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(target == nil)
            }
        }
        .padding(24)
        .frame(width: 480)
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
        if hasLongSilence {
            let ends = [("au début", leadingSilence ?? 0, 3.0), ("à la fin", trailingSilence ?? 0, 6.0)].filter { $0.1 >= $0.2 }
            parts.append("Silence de " + ends.map { "\(Int($0.1.rounded())) s \($0.0)" }.joined(separator: " et "))
        }
        return parts.joined(separator: " · ")
    }
}
