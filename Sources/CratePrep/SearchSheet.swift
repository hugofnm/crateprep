import CratePrepCore
import SwiftUI

/// Recherche Soulseek où l'utilisateur choisit lui-même le fichier.
struct SearchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var search: ManualSearch

    private enum Phase: Equatable { case idle, searching(Int), done, failed(String) }

    @State private var query: String
    /// Change à chaque recherche lancée : la précédente s'arrête.
    @State private var run = 0
    @State private var phase = Phase.idle
    @State private var hits: [SoulseekHit] = []
    @State private var order: [KeyPathComparator<SoulseekHit>] = []
    @State private var sureOnly = false

    init(search: ManualSearch) {
        self.search = search
        _query = State(initialValue: SoulseekQuery.variants(for: search.entry.track).last ?? "")
    }

    private var track: Track { search.entry.track }

    var body: some View {
        let rows = hits.filter { !sureOnly || $0.warnings.isEmpty }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Artwork(track: track, size: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.title2.bold()).lineLimit(1)
                    Text([track.artist, track.duration.map(Self.time)].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                if search.entry.state.isFiled {
                    Spacer()
                    Label("Le fichier choisi remplacera celui de la clé", systemImage: "arrow.triangle.2.circlepath").font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                TextField("Recherche", text: $query, prompt: Text("Artiste et titre"))
                    .textFieldStyle(.roundedBorder).controlSize(.large).onSubmit(start)
                Button("Chercher", action: start).controlSize(.large).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || !isConnected)
            }
            table(rows)
            HStack {
                Text(status(rows.count)).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Toggle("Correspondances sûres seulement", isOn: $sureOnly).toggleStyle(.checkbox)
                Button("Fermer") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 980, height: 600)
        .task(id: run) { await launch() }
    }

    private func table(_ rows: [SoulseekHit]) -> some View {
        Table(rows, sortOrder: $order) {
            TableColumn("") { hit in
                Button("Télécharger", systemImage: "arrow.down.circle") {
                    model.download(hit, for: search)
                    dismiss()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!isConnected).help("Télécharger ce fichier")
                .contextMenu { blockButton(hit) }
            }
            .width(24)
            TableColumn("Fichier", value: \.name) { hit in
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.name).lineLimit(1).truncationMode(.middle)
                    Text(hit.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(hit.source.file.filename)
            }
            .width(min: 200, ideal: 250)
            TableColumn("Remarques") { hit in
                if hit.warnings.isEmpty {
                    Label("Correspond", systemImage: "checkmark.circle").foregroundStyle(.green)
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
            TableColumn("Débit", value: \.bitrate) { Text($0.bitrate > 0 ? "\($0.bitrate) kbps" : "–").monospacedDigit() }.width(74)
            TableColumn("Durée", value: \.length) { Text($0.length > 0 ? Self.time(Double($0.length)) : "–").monospacedDigit() }.width(48)
            TableColumn("Taille", value: \.size) { Text($0.size.formatted(.byteCount(style: .file))).monospacedDigit() }.width(66)
            TableColumn("Chez", value: \.wait) { hit in
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.source.username).lineLimit(1)
                    Text(hit.source.freeSlots ? "Disponible · \(DownloadsView.speed(Double(hit.speed)))" : "\(hit.queue) en attente")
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
                    Text(count > 0 ? "\(count) fichiers trouvés…" : "Recherche…").foregroundStyle(.secondary)
                }
            case .failed(let message):
                ContentUnavailableView("Recherche impossible", systemImage: "exclamationmark.triangle", description: Text(message))
            case .done where rows.isEmpty:
                ContentUnavailableView("Aucun fichier", systemImage: "magnifyingglass",
                                       description: Text(hits.isEmpty ? "Essaie avec moins de mots." : "Décoche « Correspondances sûres seulement » pour voir les autres."))
            case .idle, .done: EmptyView()
            }
        }
    }

    private var isConnected: Bool { model.slskdStatus == .running }

    private func blockButton(_ hit: SoulseekHit) -> some View {
        Button("Bloquer \(hit.source.username)") {
            model.block(hit.source.username)
            hits.removeAll { $0.source.username == hit.source.username }
        }
    }

    private func start() { run += 1 }

    private func launch() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        guard isConnected else { return phase = .failed("Soulseek n'est pas connecté : vérifie les réglages.") }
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
        return "\(shown) fichiers · \(sure) sans réserve"
    }

    private static func time(_ seconds: Double) -> String { Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)) }
}
