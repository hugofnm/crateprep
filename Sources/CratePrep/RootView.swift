import CratePrepCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var showsImport = false
    @State private var showsMaster = false
    @State private var toRemove: Playlist?
    @State private var toRename: Playlist?
    @State private var newName = ""

    var body: some View {
        @Bindable var model = model
        Group {
            if model.playlists.isEmpty {
                WelcomeView { showsMaster = true }
            } else {
                NavigationSplitView {
                    List(selection: $model.selection) {
                        if model.settings.soulseek.enabled {
                            Label("Téléchargements", systemImage: "arrow.down.circle")
                                .badge(model.downloads.activeCount)
                                .tag(DownloadsView.selectionID)
                        }
                        Label("Liste noire", systemImage: "nosign").badge(model.blacklist.count + model.playlists.reduce(0) { $0 + ($1.blacklist?.count ?? 0) }).tag(BlacklistView.selectionID)
                        Label("Clé USB", systemImage: "externaldrive")
                            .badge(model.playlists.reduce(0) { $0 + $1.entries.count { $0.currentReport?.hasProblem == true } })
                            .tag(KeyView.selectionID)
                        let masters = model.playlists.filter(\.isMaster), singles = model.playlists.filter { !$0.isMaster }
                        if !masters.isEmpty { Section("Master playlists") { rows(masters) } }
                        if !singles.isEmpty { Section("Playlists") { rows(singles) } }
                    }
                    .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
                    .toolbar {
                        Button("Tout synchroniser", systemImage: "arrow.triangle.2.circlepath") { Task { await model.refreshAll() } }
                            .help("Récupère les nouveautés de toutes les playlists")
                            .disabled(!model.refreshing.isEmpty)
                        Menu("Ajouter", systemImage: "plus") {
                            Button("Ajouter une playlist…") { showsImport = true }.keyboardShortcut("n")
                            Button("Nouvelle master playlist…") { showsMaster = true }.keyboardShortcut("n", modifiers: [.command, .shift])
                        }
                            .popover(isPresented: $showsImport, arrowEdge: .bottom) {
                                ImportField { showsImport = false }.padding(16).frame(width: 420)
                            }
                    }
                } detail: {
                    if model.selection == DownloadsView.selectionID {
                        DownloadsView()
                    } else if model.selection == BlacklistView.selectionID {
                        BlacklistView()
                    } else if model.selection == KeyView.selectionID {
                        KeyView()
                    } else if let playlist = model.playlist(model.selection) {
                        PlaylistView(playlist: playlist).id(playlist.id)
                    } else {
                        ContentUnavailableView("Choisis une playlist", systemImage: "music.note.list")
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let notice = model.notice {
                HStack(spacing: 14) {
                    Text(notice.text).lineLimit(2)
                    if let id = notice.undoID { Button("Annuler") { model.undo(id) } }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: .capsule)
                .shadow(radius: 8, y: 2)
                .padding(20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.notice)
        .sheet(isPresented: $showsMaster) { SourcesSheet() }
        .sheet(item: $model.manualSearch) { SearchSheet(search: $0) }
        .alert("Renommer la master playlist", isPresented: Binding(get: { toRename != nil }, set: { if !$0 { toRename = nil } }), presenting: toRename) { playlist in
            TextField("Nom", text: $newName)
            Button("Renommer") { model.rename(playlist.id, to: newName) }
            Button("Annuler", role: .cancel) {}
        }
        .alert("Oups", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.alert ?? "")
        }
        .confirmationDialog("Retirer « \(toRemove?.name ?? "") » de CratePrep ?",
                            isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { playlist in
            Button("Retirer", role: .destructive) { model.remove(playlist.id) }
        } message: { playlist in
            Text(playlist.isMaster ? "Les playlists qu'elle réunit sont retirées aussi. Les morceaux déjà rangés restent sur la clé."
                : "Les morceaux déjà rangés restent sur la clé.")
        }
    }

    private func rows(_ playlists: [Playlist]) -> some View {
        ForEach(playlists) { playlist in
            let isOffline = model.isOffline(playlist)
            SidebarRow(playlist: playlist, isOffline: isOffline)
                .contextMenu {
                    Button("Synchroniser") { Task { await model.refresh(playlist.id) } }.disabled(isOffline)
                    if playlist.isMaster { Button("Renommer…") { newName = playlist.name; toRename = playlist } }
                    Button("Retirer…", role: .destructive) { toRemove = playlist }.disabled(isOffline)
                }
        }
    }
}

private struct WelcomeView: View {
    var createMaster: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 104, height: 104)
            VStack(spacing: 8) {
                Text("Colle une playlist").font(.largeTitle.bold())
                Text("Apple Music, Deezer ou Spotify : CratePrep retrouve tes fichiers, complète leurs tags et les range sur ta clé.")
                    .foregroundStyle(.secondary)
            }
            ImportField().frame(maxWidth: 520)
            Button("Réunir plusieurs playlists dans une master playlist…", action: createMaster).buttonStyle(.link)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ImportField: View {
    @Environment(AppModel.self) private var model
    @State private var link = ""
    @FocusState private var focused: Bool
    var onSuccess: () -> Void = {}

    var body: some View {
        HStack {
            TextField("Lien de la playlist", text: $link, prompt: Text("Apple Music, Deezer ou Spotify"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focused)
                .onSubmit(submit)
            Button(action: submit) {
                ZStack {
                    Text("Importer").opacity(model.isImporting ? 0 : 1)
                    if model.isImporting { ProgressView().controlSize(.small) }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(link.isEmpty || model.isImporting)
        }
        .onAppear {
            focused = true
            if let text = NSPasteboard.general.string(forType: .string), (try? PlaylistLink(text)) != nil || PlaylistLink.isShort(text) {
                link = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private func submit() {
        Task { if await model.importPlaylist(link) { link = ""; onSuccess() } }
    }
}

private struct SidebarRow: View {
    var playlist: Playlist
    var isOffline: Bool

    var body: some View {
        let tally = Tally(playlist)
        HStack(spacing: 10) {
            Artwork(track: playlist.entries.first?.track, size: 34).opacity(isOffline ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).lineLimit(1).foregroundStyle(isOffline ? .secondary : .primary)
                Text(isOffline ? "Hors ligne" : "\(tally.done) sur \(tally.wanted)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.vertical, 3)
        .badge(tally.review + tally.doubts)
    }
}

struct Artwork: View {
    var track: Track?
    var size: CGFloat

    var body: some View {
        AsyncImage(url: track?.artworkURL(size: Int(size * 2))) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Rectangle().fill(.quaternary)
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: max(5, size * 0.1)))
        .accessibilityHidden(true)
    }
}

struct Tally {
    var total = 0, done = 0, active = 0, review = 0, missing = 0
    /// Morceaux en pause à cause d'un doublon possible.
    var doubts = 0
    /// Liste noire, ou déjà dans une autre playlist.
    var excluded = 0
    var wanted: Int { total - excluded }

    init(_ playlist: Playlist) {
        let held = playlist.heldIDs
        for entry in playlist.entries {
            total += 1
            if entry.exclusion != nil, !entry.state.isFiled { excluded += 1; continue }
            if held.contains(entry.id), !entry.state.isFiled { doubts += 1; continue }
            switch entry.state {
            case .done: done += 1
            case .ready, .processing: active += 1
            case .review, .failed: review += 1
            case .missing: missing += 1
            }
        }
    }
}
