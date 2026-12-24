import CratePrepCore
import SwiftUI

/// Création d'une master playlist, ou ajout de playlists à une master existante.
struct SourcesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var master: Playlist?
    @State private var name = ""
    @State private var chosen: Set<String> = []
    @State private var links = ""

    private var linkList: [String] {
        links.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var body: some View {
        let singles = model.playlists.filter { !$0.isMaster }
        VStack(alignment: .leading, spacing: 16) {
            Text(master.map { "Ajouter à « \($0.name) »" } ?? "Nouvelle master playlist").font(.title2.bold())
            Text("Les playlists sont réunies dans un seul dossier, sans doublons.").foregroundStyle(.secondary)
            if master == nil {
                TextField("Nom", text: $name, prompt: Text("Techno")).textFieldStyle(.roundedBorder).controlSize(.large)
            }
            if !singles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Playlists déjà importées").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(singles) { playlist in
                                Toggle(isOn: Binding { chosen.contains(playlist.id) } set: { on in
                                    if on { chosen.insert(playlist.id) } else { chosen.remove(playlist.id) }
                                }) {
                                    Text(playlist.name) + Text("  \(playlist.entries.count) titres · \(MusicService(host: playlist.url?.host())?.label ?? "")").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(singles.isEmpty ? "Liens Apple Music, Deezer ou Spotify, un par ligne" : "Autres liens Apple Music, Deezer ou Spotify, un par ligne").font(.headline)
                // Un champ simple validerait la feuille avec Entrée au lieu d'aller à la ligne.
                TextEditor(text: $links)
                    .font(.body).scrollContentBackground(.hidden).padding(6).frame(height: 76)
                    .background(.background, in: .rect(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                    .accessibilityLabel("Liens des playlists")
            }
            HStack {
                if model.isImporting { ProgressView().controlSize(.small); Text("Lecture des playlists…").foregroundStyle(.secondary) }
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(master == nil ? "Créer" : "Ajouter", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isImporting || (chosen.isEmpty && linkList.isEmpty)
                        || (master == nil && name.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .padding(24)
        .frame(width: 480)
        // L'alerte de la fenêtre principale resterait cachée derrière cette feuille.
        .alert("Oups", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.alert ?? "")
        }
    }

    private func submit() {
        Task {
            let isDone = if let master {
                await model.addSources(chosen, links: linkList, to: master.id)
            } else {
                await model.createMaster(named: name.trimmingCharacters(in: .whitespaces), from: chosen, links: linkList)
            }
            if isDone { dismiss() }
        }
    }
}

/// Les playlists réunies dans une master playlist.
struct SourcesBar: View {
    @Environment(AppModel.self) private var model
    @State private var showsAdd = false
    var playlist: Playlist
    var sources: [PlaylistSource]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sources) { source in
                    Menu {
                        Button("Ouvrir dans le navigateur") { NSWorkspace.shared.open(source.url) }
                        Button("Sortir de la master playlist") { Task { await model.detach(source.id, from: playlist.id) } }.disabled(model.isOffline(playlist))
                    } label: {
                        Text("\(source.name) · \(MusicService(host: source.url.host())?.label ?? "") · \(source.tracks.count)")
                    }
                    .fixedSize()
                }
                Button("Ajouter une playlist", systemImage: "plus") { showsAdd = true }.disabled(model.isOffline(playlist))
            }
            .controlSize(.small)
        }
        .sheet(isPresented: $showsAdd) { SourcesSheet(master: playlist) }
    }
}

/// Les doublons possibles à trancher, puis ceux que l'app a fusionnés seule.
struct DuplicatesView: View {
    @Environment(AppModel.self) private var model
    var playlist: Playlist

    var body: some View {
        let entries = Dictionary(playlist.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let doubts = playlist.openDoubts
        let merged = playlist.entries.filter { $0.members != nil }
        let decisions = playlist.decisions?.count ?? 0
        List {
            Section("À vérifier") {
                if doubts.isEmpty { Text("Aucun doute à lever.").foregroundStyle(.secondary) }
                ForEach(doubts) { doubt in
                    if let first = entries[doubt.first], let second = entries[doubt.second] {
                        card(doubt, first, second)
                    }
                }
            }
            if !merged.isEmpty {
                Section("Fusionnés : un seul fichier par morceau") {
                    let tracks = Dictionary((playlist.sources ?? []).flatMap(\.tracks).map { ($0.songID, $0) }, uniquingKeysWith: { a, _ in a })
                    ForEach(merged) { entry in
                        ForEach(entry.members ?? [], id: \.self) { id in
                            if let track = tracks[id] {
                                HStack(spacing: 12) {
                                    side(tracks[entry.track.songID] ?? entry.track)
                                    Image(systemName: "equal").foregroundStyle(.tertiary)
                                    side(track)
                                    Button("Séparer") { Task { await model.separate(id, from: entry, in: playlist.id) } }.disabled(model.isOffline(playlist))
                                        .controlSize(.small).help("Ce sont deux morceaux différents : garder les deux")
                                }
                            }
                        }
                    }
                }
            }
            if decisions > 0 {
                Button("Oublier mes choix (\(decisions))") { Task { await model.forgetDecisions(in: playlist.id) } }.disabled(model.isOffline(playlist))
                    .help("Remet les doublons déjà tranchés dans « À vérifier »")
            }
        }
        .listStyle(.inset)
    }

    private func card(_ doubt: DuplicateDoubt, _ first: TrackEntry, _ second: TrackEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(doubt.reason).font(.callout).foregroundStyle(.orange)
            HStack(alignment: .top, spacing: 16) {
                choice(first, over: second, doubt)
                choice(second, over: first, doubt)
            }
            Button("Garder les deux") { Task { await model.decide(doubt, keep: nil, in: playlist.id) } }.disabled(model.isOffline(playlist)).controlSize(.small)
        }
        .padding(.vertical, 8)
    }

    private func choice(_ entry: TrackEntry, over other: TrackEntry, _ doubt: DuplicateDoubt) -> some View {
        // Le fichier de l'autre est déjà sur la clé : le remplacer y laisserait un doublon.
        let isLocked = other.state.isFiled && !entry.state.isFiled
        return VStack(alignment: .leading, spacing: 8) {
            side(entry.track, sources: entry.sources)
            Button("Garder seulement celui-ci") { Task { await model.decide(doubt, keep: entry.id, in: playlist.id) } }.disabled(model.isOffline(playlist))
                .controlSize(.small)
                .disabled(isLocked)
                .help(isLocked ? "L'autre version est déjà rangée sur la clé" : "L'autre version ne sera pas téléchargée")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func side(_ track: Track, sources: [String]? = nil) -> some View {
        HStack(spacing: 10) {
            Artwork(track: track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(2)
                HStack(spacing: 6) {
                    Text(track.artist).lineLimit(1)
                    if let duration = track.duration { Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond)).monospacedDigit() }
                }
                .font(.callout).foregroundStyle(.secondary)
                if let sources {
                    Text(names(sources)).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func names(_ ids: [String]) -> String {
        (playlist.sources ?? []).filter { ids.contains($0.id) }.map(\.name).joined(separator: ", ")
    }
}
