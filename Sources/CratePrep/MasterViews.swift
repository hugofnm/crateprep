import CratePrepCore
import SwiftUI

/// Creation of a master playlist, or addition of playlists to an existing one.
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
            Text(master.map { "Add to “\($0.name)”" } ?? "New master playlist").font(.title2.bold())
            Text("The playlists are combined into a single folder, without duplicates.").foregroundStyle(.secondary)
            if master == nil {
                TextField("Name", text: $name, prompt: Text("Techno")).textFieldStyle(.roundedBorder).controlSize(.large)
            }
            if !singles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Playlists already imported").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(singles) { playlist in
                                Toggle(isOn: Binding { chosen.contains(playlist.id) } set: { on in
                                    if on { chosen.insert(playlist.id) } else { chosen.remove(playlist.id) }
                                }) {
                                    Text(playlist.name) + Text("  \(playlist.entries.count) tracks · \(MusicService(host: playlist.url?.host())?.label ?? "")").foregroundStyle(.secondary)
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
                Text(singles.isEmpty ? "Apple Music, Deezer or Spotify links, one per line" : "Other Apple Music, Deezer or Spotify links, one per line").font(.headline)
                // A plain field would submit the sheet on Return instead of starting a new line.
                TextEditor(text: $links)
                    .font(.body).scrollContentBackground(.hidden).padding(6).frame(height: 76)
                    .background(.background, in: .rect(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                    .accessibilityLabel("Playlist links")
            }
            HStack {
                if model.isImporting { ProgressView().controlSize(.small); Text("Reading playlists…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(master == nil ? "Create" : "Add", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isImporting || (chosen.isEmpty && linkList.isEmpty)
                        || (master == nil && name.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .padding(24)
        .frame(width: 480)
        // The alert of the main window would stay hidden behind this sheet.
        .alert("Oops", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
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

/// The playlists combined into a master playlist.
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
                        Button("Open in Browser") { NSWorkspace.shared.open(source.url) }
                        Button("Take Out of the Master Playlist") { Task { await model.detach(source.id, from: playlist.id) } }.disabled(model.isOffline(playlist))
                    } label: {
                        Text("\(source.name) · \(MusicService(host: source.url.host())?.label ?? "") · \(source.tracks.count)")
                    }
                    .fixedSize()
                }
                Button("Add a playlist", systemImage: "plus") { showsAdd = true }.disabled(model.isOffline(playlist))
            }
            .controlSize(.small)
        }
        .sheet(isPresented: $showsAdd) { SourcesSheet(master: playlist) }
    }
}

/// Possible duplicates to settle, then those the app merged by itself.
struct DuplicatesView: View {
    @Environment(AppModel.self) private var model
    var playlist: Playlist

    var body: some View {
        let entries = Dictionary(playlist.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let doubts = playlist.openDoubts
        let merged = playlist.entries.filter { $0.members != nil }
        let decisions = playlist.decisions?.count ?? 0
        List {
            Section("To review") {
                if doubts.isEmpty { Text("No doubts to settle.").foregroundStyle(.secondary) }
                ForEach(doubts) { doubt in
                    if let first = entries[doubt.first], let second = entries[doubt.second] {
                        card(doubt, first, second)
                    }
                }
            }
            if !merged.isEmpty {
                Section("Merged: a single file per track") {
                    let tracks = Dictionary((playlist.sources ?? []).flatMap(\.tracks).map { ($0.songID, $0) }, uniquingKeysWith: { a, _ in a })
                    ForEach(merged) { entry in
                        ForEach(entry.members ?? [], id: \.self) { id in
                            if let track = tracks[id] {
                                HStack(spacing: 12) {
                                    side(tracks[entry.track.songID] ?? entry.track)
                                    Image(systemName: "equal").foregroundStyle(.tertiary)
                                    side(track)
                                    Button("Separate") { Task { await model.separate(id, from: entry, in: playlist.id) } }.disabled(model.isOffline(playlist))
                                        .controlSize(.small).help("These are two different tracks: keep both")
                                }
                            }
                        }
                    }
                }
            }
            if decisions > 0 {
                Button("Forget My Choices (\(decisions))") { Task { await model.forgetDecisions(in: playlist.id) } }.disabled(model.isOffline(playlist))
                    .help("Puts the duplicates already settled back in “To review”")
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
            Button("Keep Both") { Task { await model.decide(doubt, keep: nil, in: playlist.id) } }.disabled(model.isOffline(playlist)).controlSize(.small)
        }
        .padding(.vertical, 8)
    }

    private func choice(_ entry: TrackEntry, over other: TrackEntry, _ doubt: DuplicateDoubt) -> some View {
        // The file of the other one is already on the drive: replacing it would leave a duplicate there.
        let isLocked = other.state.isFiled && !entry.state.isFiled
        return VStack(alignment: .leading, spacing: 8) {
            side(entry.track, sources: entry.sources)
            Button("Keep Only This One") { Task { await model.decide(doubt, keep: entry.id, in: playlist.id) } }.disabled(model.isOffline(playlist))
                .controlSize(.small)
                .disabled(isLocked)
                .help(isLocked ? "The other version is already filed on the drive" : "The other version will not be downloaded")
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
