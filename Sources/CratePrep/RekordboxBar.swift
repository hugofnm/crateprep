import CratePrepCore
import SwiftUI

/// Choice of the rekordbox playlist that follows the folder, and state of the sync.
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
                            Button("Remove These \(count)") { model.rekordbox.confirmRemoval(for: playlist.id) }.controlSize(.small)
                        }
                        Spacer(minLength: 0)
                    }
                    if let count = model.rekordbox.withdrawn[playlist.id]?.count, count > 0 {
                        HStack {
                            Label("\(count) files of the folder were taken out of the playlist in rekordbox.", systemImage: "arrow.uturn.backward")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Put Back") { model.restoreWithdrawn(playlist.id) }.controlSize(.small).disabled(model.rekordbox.isSyncing)
                        }
                    }
                    if let analysing = model.rekordbox.analysing {
                        if analysing.id == playlist.id {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Analysing in rekordbox, \(analysing.left) left…").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } else { analysisHint }
                    if let error = model.rekordbox.analysisError { Text(error).font(.caption).foregroundStyle(.orange) }
                }
            } else {
                // Keeps the task below active without taking up space.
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
                Button("Sync Now") { model.rekordbox.request(after: .zero) }
                Button("Stop Syncing", role: .destructive) { model.link(playlist.id, to: nil) }
            }
        } label: {
            Label(playlist.rekordbox.map { "rekordbox: \($0.name)" } ?? "Link to a rekordbox playlist…", systemImage: "link").lineLimit(1)
        }
        .fixedSize()
        .help("The rekordbox playlist of the drive follows the folder: files added and removed")
        // The list may have changed in rekordbox since the page was opened.
        .onHover { if $0 { Task { await load() } } }
    }

    @ViewBuilder private var status: some View {
        switch phase {
        case .waitingForRekordbox?: Text("Close rekordbox so that the drive can be updated.")
        case .syncing?: Text("Updating the drive…")
        case .asksRemoval(let count)?: Text("\(count) files have disappeared from the folder. Nothing is removed from rekordbox without your consent.").foregroundStyle(.orange)
        case .failed(let message)?: Text(message).foregroundStyle(.orange).help(message)
        case .finished(let added, let removed, let unreadable)?: Text(summary(added, removed, unreadable))
        case nil: if playlist.rekordbox?.lastSync != nil { Text(summary(0, 0, 0)) }
        }
    }

    @ViewBuilder private var analysisHint: some View {
        let needs = model.rekordbox.needs[playlist.id], known = needs?.known.count ?? 0, new = needs?.new.count ?? 0
        if known > 0 {
            Label("\(known) tracks to reanalyse: the file has changed since, or the analysis was not done. In the rekordbox Collection, select them and choose Track › Analyze Track. Allow one minute per track, and only close rekordbox once this message has disappeared.",
                  systemImage: "waveform.badge.exclamationmark").font(.caption).foregroundStyle(.secondary).lineLimit(5)
        }
        if new > 0 { importHint(new) }
        if known + new == 0, needs != nil, let count = model.rekordbox.unanalysed[playlist.id], count > 0 {
            Label("Analysis finished on the Mac. Close rekordbox to copy it to the drive.", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func importHint(_ count: Int) -> some View {
        HStack {
            Label("\(count) tracks without BPM or waveform. CratePrep can have rekordbox import the folder, wait for the analysis and copy it to the drive.",
                  systemImage: "waveform").font(.caption).foregroundStyle(.secondary).lineLimit(4)
            Button("Analyse") { Task { await model.rekordbox.analyse(playlist.id) } }.controlSize(.small)
                .help("Opens rekordbox in the foreground for a few seconds: do not touch the keyboard during that time")
            if let folder = playlist.destination?.resolve() {
                Button("Show Folder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }.controlSize(.small)
            }
        }
    }

    private func summary(_ added: Int, _ removed: Int, _ unreadable: Int) -> String {
        var parts: [String] = []
        if added > 0 { parts.append(L("\(added) added")) }
        if removed > 0 { parts.append(L("\(removed) removed")) }
        if parts.isEmpty { parts.append(L("Up to date")) }
        if unreadable > 0 { parts.append(L("\(unreadable) unreadable")) }
        if let date = playlist.rekordbox?.lastSync { parts.append(date.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let root = playlist.destination?.volumeRoot() else { return choices = [] }
        choices = await Task.detached { (try? RekordboxSync.playlists(on: root)) ?? [] }.value
    }
}
