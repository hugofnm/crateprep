import CratePrepCore
import SwiftUI

/// Tracks not to download, everywhere or in a single playlist.
struct BlacklistView: View {
    static let selectionID = "blacklist"

    private struct Group: Identifiable {
        /// Absent for the common list.
        var playlistID: String?
        var title: String
        var tracks: [Track]
        var id: String { playlistID ?? "" }
    }

    @Environment(AppModel.self) private var model
    @State private var search = ""

    var body: some View {
        let all = [Group(title: L("All playlists"), tracks: model.blacklist)]
            + model.playlists.map { Group(playlistID: $0.id, title: L("Only in “\($0.name)”"), tracks: $0.blacklist ?? []) }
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
                ContentUnavailableView("Blacklist empty", systemImage: "nosign",
                                       description: Text("In a playlist, tick some tracks then click “Blacklist”. They will no longer be downloaded or filed, everywhere or only in that playlist."))
            } else if groups.isEmpty {
                ContentUnavailableView("No results", systemImage: "music.note")
            }
        }
        .searchable(text: $search, prompt: "Title or artist")
        .navigationTitle("Blacklist")
    }

    private func row(_ track: Track, in playlistID: String?) -> some View {
        HStack(spacing: 12) {
            Artwork(track: track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                Text(track.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("Allow Again") { model.unblacklist(track, onlyIn: playlistID) }.controlSize(.small)
                .help("This track can be downloaded again")
        }
        .padding(.vertical, 4)
        .listRowSeparator(.hidden)
    }
}
