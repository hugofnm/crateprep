import CratePrepCore
import SwiftUI

/// Manual search where the user picks the file: Soulseek or Deezer tab.
struct SearchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var search: ManualSearch

    private enum Tab: String, CaseIterable { case soulseek = "Soulseek", deezer = "Deezer" }

    @State private var tab = Tab.soulseek

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Picker("Source", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented).labelsHidden()
            switch tab {
            case .soulseek: SoulseekSearchTab(search: search, dismiss: dismiss)
            case .deezer: DeezerSearchTab(search: search, dismiss: dismiss)
            }
        }
        .padding(20)
        .frame(width: 980, height: 600)
    }

    private var header: some View {
        let track = search.entry.track
        return HStack(spacing: 14) {
            Artwork(track: track, size: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.title2.bold()).lineLimit(1)
                Text([track.artist, track.duration.map(Self.time)].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            if search.entry.state.isFiled {
                Spacer()
                Label("The chosen file will replace the one on the drive", systemImage: "arrow.triangle.2.circlepath").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    static func time(_ seconds: Double) -> String { Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)) }
}

// MARK: - Soulseek tab

private struct SoulseekSearchTab: View {
    @Environment(AppModel.self) private var model
    var search: ManualSearch
    var dismiss: DismissAction

    private enum Phase: Equatable { case idle, searching(Int), done, failed(String) }

    @State private var query: String
    @State private var run = 0
    @State private var phase = Phase.idle
    @State private var hits: [SoulseekHit] = []
    @State private var order: [KeyPathComparator<SoulseekHit>] = []
    @State private var sureOnly = false

    init(search: ManualSearch, dismiss: DismissAction) {
        self.search = search
        self.dismiss = dismiss
        _query = State(initialValue: SoulseekQuery.variants(for: search.entry.track).last ?? "")
    }

    private var track: Track { search.entry.track }
    private var isConnected: Bool { model.slskdStatus == .running }

    var body: some View {
        let rows = hits.filter { !sureOnly || $0.warnings.isEmpty }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search", text: $query, prompt: Text("Artist and title"))
                    .textFieldStyle(.roundedBorder).controlSize(.large).onSubmit(start)
                Button("Find", action: start).controlSize(.large).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || !isConnected)
            }
            table(rows)
            HStack {
                Text(status(rows.count)).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Toggle("Sure matches only", isOn: $sureOnly).toggleStyle(.checkbox)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .task(id: run) { await launch() }
    }

    private func table(_ rows: [SoulseekHit]) -> some View {
        Table(rows, sortOrder: $order) {
            TableColumn("") { hit in
                Button("Download", systemImage: "arrow.down.circle") {
                    model.download(hit, for: search)
                    dismiss()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!isConnected).help("Download this file")
                .contextMenu { blockButton(hit) }
            }
            .width(24)
            TableColumn("File", value: \.name) { hit in
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.name).lineLimit(1).truncationMode(.middle)
                    Text(hit.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(hit.source.file.filename)
            }
            .width(min: 200, ideal: 250)
            TableColumn("Remarks") { hit in
                if hit.warnings.isEmpty {
                    Label("Matches", systemImage: "checkmark.circle").foregroundStyle(.green)
                } else {
                    let text = hit.warnings.joined(separator: ", ")
                    Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).lineLimit(2).help(text)
                }
            }
            .width(min: 120, ideal: 170)
            TableColumn("Format", value: \.format) { hit in
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.format)
                    if let target = hit.source.conversion { Text("→ \(target.label)").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .width(56)
            TableColumn("Bitrate", value: \.bitrate) { Text($0.bitrate > 0 ? "\($0.bitrate) kbps" : "–").monospacedDigit() }.width(74)
            TableColumn("Duration", value: \.length) { Text($0.length > 0 ? SearchSheet.time(Double($0.length)) : "–").monospacedDigit() }.width(48)
            TableColumn("Size", value: \.size) { Text($0.size.formatted(.byteCount(style: .file))).monospacedDigit() }.width(66)
            TableColumn("From", value: \.wait) { hit in
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.source.username).lineLimit(1)
                    Text(hit.source.freeSlots ? "Available · \(DownloadsView.speed(Double(hit.speed)))" : "\(hit.queue) waiting")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .contextMenu { blockButton(hit) }
            }
            .width(min: 90, ideal: 140)
        }
        .onChange(of: order) { _, new in hits.sort(using: new) }
        .overlay {
            switch phase {
            case .searching(let count):
                VStack(spacing: 10) {
                    ProgressView()
                    Text(count > 0 ? "\(count) files found…" : "Searching…").foregroundStyle(.secondary)
                }
            case .failed(let message):
                ContentUnavailableView("Search failed", systemImage: "exclamationmark.triangle", description: Text(message))
            case .done where rows.isEmpty:
                ContentUnavailableView("No files", systemImage: "magnifyingglass",
                                       description: Text(hits.isEmpty ? "Try with fewer words." : "Untick “Sure matches only” to see the others."))
            case .idle, .done: EmptyView()
            }
        }
    }

    private func blockButton(_ hit: SoulseekHit) -> some View {
        Button("Block \(hit.source.username)") {
            model.block(hit.source.username)
            hits.removeAll { $0.source.username == hit.source.username }
        }
    }

    private func start() { run += 1 }

    private func launch() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        guard isConnected else { return phase = .failed(L("Soulseek is not connected: check the settings.")) }
        hits = []
        order = []
        phase = .searching(0)
        do {
            let responses = try await model.downloads.manualSearch(text) { phase = .searching($0) }
            let track = track, preferences = model.settings.soulseek
            let found = await Task.detached(priority: .userInitiated) { SlskdPicker.hits(from: responses, track: track, preferences: preferences) }.value
            guard !Task.isCancelled else { return }
            hits = found
            phase = .done
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription) }
        }
    }

    private func status(_ shown: Int) -> String {
        guard phase == .done, !hits.isEmpty else { return "" }
        let sure = hits.filter(\.warnings.isEmpty).count
        return L("\(shown) files · \(sure) without reservations")
    }
}

// MARK: - Deezer tab

private struct DeezerSearchTab: View {
    @Environment(AppModel.self) private var model
    var search: ManualSearch
    var dismiss: DismissAction

    private enum Phase: Equatable {
        case idle, searching, results, failed(String)
    }

    @State private var phase = Phase.idle
    @State private var results: [DeezerSearchResult] = []

    private var track: Track { search.entry.track }
    private var isEnabled: Bool { model.settings.deezer.enabled }

    var body: some View {
        VStack(spacing: 12) {
            switch phase {
            case .idle:
                Spacer()
                if !isEnabled {
                    ContentUnavailableView("Deezer is disabled", systemImage: "music.quarternote.3",
                                           description: Text("Enable Deezer in the settings."))
                } else {
                    Button(action: startSearch) {
                        Label("Search “\(track.artist) – \(track.title)” on Deezer", systemImage: "magnifyingglass")
                    }
                    .controlSize(.large)
                }
                Spacer()
            case .searching:
                Spacer()
                ProgressView("Searching on Deezer\u{2026}")
                Spacer()
            case .results:
                resultsList
            case .failed(let message):
                Spacer()
                ContentUnavailableView("Search failed", systemImage: "exclamationmark.triangle", description: Text(message))
                Button("Try Again", action: startSearch).controlSize(.large)
                Spacer()
            }
            HStack {
                if phase == .results {
                    Text("\(results.count) results").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private var resultsList: some View {
        List(results, id: \.trackId) { result in
            HStack(spacing: 12) {
                Button { startDownload(result) } label: {
                    Image(systemName: "arrow.down.circle").font(.title3)
                }
                .buttonStyle(.borderless).help("Download this track")
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.title).fontWeight(.medium).lineLimit(1)
                    Text(verbatim: result.album.isEmpty ? result.artist : "\(result.artist) · \(result.album)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if result.duration > 0 {
                    Text(SearchSheet.time(Double(result.duration))).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .listStyle(.plain)
    }

    private func startSearch() {
        phase = .searching
        Task {
            do {
                let client = DeezerDownloadClient()
                let found = try await client.search(artist: track.artist, title: track.title)
                guard !found.isEmpty else { throw DeezerDownloadError.notFound }
                results = Array(found.prefix(5))
                phase = .results
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func startDownload(_ result: DeezerSearchResult) {
        model.downloadFromDeezer(result, for: search)
        dismiss()
    }
}
