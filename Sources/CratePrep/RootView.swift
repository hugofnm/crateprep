import CratePrepCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var showsImport = false
    @State private var toRemove: Playlist?

    var body: some View {
        @Bindable var model = model
        Group {
            if model.playlists.isEmpty {
                WelcomeView()
            } else {
                NavigationSplitView {
                    List(model.playlists, selection: $model.selection) { playlist in
                        SidebarRow(playlist: playlist)
                            .contextMenu {
                                Button("Actualiser") { Task { await model.refresh(playlist.id) } }
                                Button("Retirer…", role: .destructive) { toRemove = playlist }
                            }
                    }
                    .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
                    .toolbar {
                        Button("Ajouter une playlist", systemImage: "plus") { showsImport = true }
                            .keyboardShortcut("n")
                            .popover(isPresented: $showsImport, arrowEdge: .bottom) {
                                ImportField { showsImport = false }.padding(16).frame(width: 420)
                            }
                    }
                } detail: {
                    if let playlist = model.playlist(model.selection) {
                        PlaylistView(playlist: playlist).id(playlist.id)
                    } else {
                        ContentUnavailableView("Choisis une playlist", systemImage: "music.note.list")
                    }
                }
            }
        }
        .alert("Oups", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.alert ?? "")
        }
        .confirmationDialog("Retirer « \(toRemove?.name ?? "") » de CratePrep ?",
                            isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { playlist in
            Button("Retirer", role: .destructive) { model.remove(playlist.id) }
        } message: { _ in
            Text("Les morceaux déjà rangés restent sur la clé.")
        }
    }
}

private struct WelcomeView: View {
    var body: some View {
        VStack(spacing: 28) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 104, height: 104)
            VStack(spacing: 8) {
                Text("Colle une playlist Apple Music").font(.largeTitle.bold())
                Text("CratePrep retrouve tes fichiers, complète leurs tags et les range sur ta clé.")
                    .foregroundStyle(.secondary)
            }
            ImportField().frame(maxWidth: 520)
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
            TextField("Lien de la playlist", text: $link, prompt: Text("https://music.apple.com/fr/playlist/…"))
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
            if let text = NSPasteboard.general.string(forType: .string), (try? PlaylistLink(text)) != nil {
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

    var body: some View {
        let tally = Tally(playlist)
        HStack(spacing: 10) {
            Artwork(track: playlist.entries.first?.track, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).lineLimit(1)
                Text("\(tally.done) sur \(tally.total)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.vertical, 3)
        .badge(tally.review)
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

    init(_ playlist: Playlist) {
        for entry in playlist.entries {
            total += 1
            switch entry.state {
            case .done: done += 1
            case .ready, .processing: active += 1
            case .review, .failed: review += 1
            case .missing: missing += 1
            }
        }
    }
}
