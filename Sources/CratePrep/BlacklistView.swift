import CratePrepCore
import SwiftUI

/// Morceaux à ne pas télécharger, partout ou dans une seule playlist.
struct BlacklistView: View {
    static let selectionID = "blacklist"

    private struct Group: Identifiable {
        /// Absent pour la liste commune.
        var playlistID: String?
        var title: String
        var tracks: [Track]
        var id: String { playlistID ?? "" }
    }

    @Environment(AppModel.self) private var model
    @State private var search = ""

    var body: some View {
        let all = [Group(title: "Toutes les playlists", tracks: model.blacklist)]
            + model.playlists.map { Group(playlistID: $0.id, title: "Seulement dans « \($0.name) »", tracks: $0.blacklist ?? []) }
        let groups = all.map { group in
            var group = group
            group.tracks = group.tracks.reversed().filter { search.isEmpty || "\($0.title) \($0.artist)".localizedStandardContains(search) }
            return group
        }.filter { !$0.tracks.isEmpty }
        List {
            ForEach(groups) { group in
                Section(group.title) {
                    ForEach(group.tracks, id: \.songID) { row($0, in: group.playlistID) }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if all.allSatisfy(\.tracks.isEmpty) {
                ContentUnavailableView("Liste noire vide", systemImage: "nosign",
                                       description: Text("Dans une playlist, coche des morceaux puis clique sur « Liste noire ». Ils ne seront plus téléchargés ni rangés, partout ou seulement dans cette playlist."))
            } else if groups.isEmpty {
                ContentUnavailableView("Aucun résultat", systemImage: "music.note")
            }
        }
        .searchable(text: $search, prompt: "Titre ou artiste")
        .navigationTitle("Liste noire")
    }

    private func row(_ track: Track, in playlistID: String?) -> some View {
        HStack(spacing: 12) {
            Artwork(track: track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                Text(track.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("Rétablir") { model.unblacklist(track, onlyIn: playlistID) }.controlSize(.small)
                .help("Ce morceau pourra de nouveau être téléchargé")
        }
        .padding(.vertical, 4)
        .listRowSeparator(.hidden)
    }
}
