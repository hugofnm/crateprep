import CratePrepCore
import SwiftUI

/// Choix de la playlist rekordbox qui suit le dossier, et état de la synchronisation.
struct RekordboxBar: View {
    @Environment(AppModel.self) private var model
    @State private var choices: [[String]] = []
    var playlist: Playlist

    var body: some View {
        Group {
            if playlist.rekordbox != nil || !choices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        menu
                        status.font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        if case .asksRemoval(let count)? = phase {
                            Button("Retirer les \(count)") { model.rekordbox.confirmRemoval(for: playlist.id) }.controlSize(.small)
                        }
                        Spacer(minLength: 0)
                    }
                    if let count = model.rekordbox.withdrawn[playlist.id]?.count, count > 0 {
                        HStack {
                            Label("\(count) fichier\(count > 1 ? "s" : "") du dossier \(count > 1 ? "ont été sortis" : "a été sorti") de la playlist dans rekordbox.", systemImage: "arrow.uturn.backward")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Remettre") { model.restoreWithdrawn(playlist.id) }.controlSize(.small).disabled(model.rekordbox.isSyncing)
                        }
                    }
                    if let analysing = model.rekordbox.analysing {
                        if analysing.id == playlist.id {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Analyse dans rekordbox, reste \(analysing.left)…").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } else { analysisHint }
                    if let error = model.rekordbox.analysisError { Text(error).font(.caption).foregroundStyle(.orange) }
                }
            } else {
                // Garde la tâche ci-dessous active sans prendre de place.
                Color.clear.frame(height: 0)
            }
        }
        .task(id: "\(playlist.id) \(playlist.destination?.displayPath ?? "") \(model.mountRevision)") { await load() }
    }

    private var phase: RekordboxCenter.Phase? { model.rekordbox.phases[playlist.id] }

    private var menu: some View {
        Menu {
            ForEach(choices, id: \.self) { path in
                Button { model.link(playlist.id, to: path) } label: {
                    if path == playlist.rekordbox?.playlist { Label(path.joined(separator: " › "), systemImage: "checkmark") } else { Text(path.joined(separator: " › ")) }
                }
            }
            if playlist.rekordbox != nil {
                Divider()
                Button("Synchroniser maintenant") { model.rekordbox.request(after: .zero) }
                Button("Ne plus synchroniser", role: .destructive) { model.link(playlist.id, to: nil) }
            }
        } label: {
            Label(playlist.rekordbox.map { "rekordbox : \($0.name)" } ?? "Lier à une playlist rekordbox…", systemImage: "link").lineLimit(1)
        }
        .fixedSize()
        .help("La playlist rekordbox de la clé suit le dossier : fichiers ajoutés et retirés")
        // La liste a pu changer dans rekordbox depuis l'ouverture de la page.
        .onHover { if $0 { Task { await load() } } }
    }

    @ViewBuilder private var status: some View {
        switch phase {
        case .waitingForRekordbox?: Text("Ferme rekordbox pour que la clé soit mise à jour.")
        case .syncing?: Text("Mise à jour de la clé…")
        case .asksRemoval(let count)?: Text("\(count) fichiers ont disparu du dossier. Rien n'est retiré de rekordbox sans ton accord.").foregroundStyle(.orange)
        case .failed(let message)?: Text(message).foregroundStyle(.orange).help(message)
        case .finished(let added, let removed, let unreadable)?: Text(summary(added, removed, unreadable))
        case nil: if playlist.rekordbox?.lastSync != nil { Text(summary(0, 0, 0)) }
        }
    }

    @ViewBuilder private var analysisHint: some View {
        let needs = model.rekordbox.needs[playlist.id], known = needs?.known.count ?? 0, new = needs?.new.count ?? 0
        if known > 0 {
            Label("\(known) morceau\(known > 1 ? "x" : "") à réanalyser : \(known > 1 ? "leur fichier a changé" : "son fichier a changé") depuis, ou l'analyse n'a pas été faite. Dans la Collection de rekordbox, sélectionne-\(known > 1 ? "les" : "le") et choisis Morceau › Analyser le morceau. Compte une minute par morceau, et ne ferme rekordbox que quand ce message a disparu.",
                  systemImage: "waveform.badge.exclamationmark").font(.caption).foregroundStyle(.secondary).lineLimit(5)
        }
        if new > 0 { importHint(new) }
        if known + new == 0, needs != nil, let count = model.rekordbox.unanalysed[playlist.id], count > 0 {
            Label("Analyse terminée sur le Mac. Ferme rekordbox pour la copier sur la clé.", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func importHint(_ count: Int) -> some View {
        HStack {
            Label("\(count) morceau\(count > 1 ? "x" : "") sans BPM ni forme d'onde. CratePrep peut faire importer le dossier par rekordbox, attendre l'analyse et la copier sur la clé.",
                  systemImage: "waveform").font(.caption).foregroundStyle(.secondary).lineLimit(4)
            Button("Analyser") { Task { await model.rekordbox.analyse(playlist.id) } }.controlSize(.small)
                .help("Ouvre rekordbox quelques secondes au premier plan : ne touche pas au clavier pendant ce temps")
            if let folder = playlist.destination?.resolve() {
                Button("Afficher le dossier") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }.controlSize(.small)
            }
        }
    }

    private func summary(_ added: Int, _ removed: Int, _ unreadable: Int) -> String {
        var parts: [String] = []
        if added > 0 { parts.append("\(added) ajouté\(added > 1 ? "s" : "")") }
        if removed > 0 { parts.append("\(removed) retiré\(removed > 1 ? "s" : "")") }
        if parts.isEmpty { parts.append("À jour") }
        if unreadable > 0 { parts.append("\(unreadable) illisible\(unreadable > 1 ? "s" : "")") }
        if let date = playlist.rekordbox?.lastSync { parts.append(date.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let root = playlist.destination?.volumeRoot() else { return choices = [] }
        choices = await Task.detached { (try? RekordboxSync.playlists(on: root)) ?? [] }.value
    }
}
