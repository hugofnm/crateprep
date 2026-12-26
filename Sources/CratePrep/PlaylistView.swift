import CratePrepCore
import SwiftUI

private enum Filter: CaseIterable {
    case all, missing, review, done, duplicates, excluded

    func label(_ tally: Tally) -> String {
        switch self {
        case .all: L("All  \(tally.total)")
        case .missing: L("Missing  \(tally.missing)")
        case .review: L("To review  \(tally.review)")
        case .done: L("Filed  \(tally.done)")
        case .duplicates: L("Duplicates?  \(tally.doubts)")
        case .excluded: L("Excluded  \(tally.excluded)")
        }
    }

    func includes(_ entry: TrackEntry, isHeld: Bool) -> Bool {
        let state = entry.state
        if entry.exclusion != nil, !state.isFiled { return self == .all || self == .excluded }
        // A track on hold is neither missing nor to review: it is waiting for a choice.
        if isHeld, self != .all, !state.isFiled { return false }
        return switch (self, state) {
        case (.all, _), (.missing, .missing), (.review, .review), (.review, .failed), (.done, .done): true
        default: false
        }
    }
}

struct PlaylistView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = Filter.all
    @State private var search = ""
    /// Tracks ticked for download.
    @State private var checked: Set<String> = []
    @State private var confirmsLostKey = false
    var playlist: Playlist

    var body: some View {
        let tally = Tally(playlist), held = playlist.heldIDs, isOffline = model.isOffline(playlist)
        let newIDs = model.syncReports[playlist.id]?.newIDs ?? []
        let rows = playlist.entries.enumerated().filter { _, entry in
            filter.includes(entry, isHeld: held.contains(entry.id)) && (search.isEmpty
                || "\(entry.track.title) \(entry.track.artist)".localizedStandardContains(search))
        }
        VStack(spacing: 0) {
            header(tally, visible: rows.map(\.element), isOffline: isOffline)
            Divider()
            if filter == .duplicates {
                DuplicatesView(playlist: playlist)
            } else {
                List(rows, id: \.element.id) { index, entry in
                    TrackRow(number: index + 1, entry: entry, playlist: playlist, isNew: newIDs.contains(entry.id),
                             isHeld: held.contains(entry.id), isOffline: isOffline, showDoubt: { filter = .duplicates },
                             check: showsChecks(tally) ? check(for: entry) : nil, canCheck: canDownload(entry, held: held))
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .overlay {
                    if rows.isEmpty {
                        ContentUnavailableView(search.isEmpty ? "Nothing here" : "No results", systemImage: "music.note")
                    }
                }
            }
        }
        .navigationTitle(playlist.name)
        .searchable(text: $search, prompt: "Title or artist")
        .confirmationDialog("Use another drive for “\(playlist.name)”?", isPresented: $confirmsLostKey) {
            Button("Choose Another Folder…") { model.chooseDestination(for: playlist, keyIsLost: true) }
        } message: {
            Text("The tracks filed on the old drive will have to be collected again. If you have a backup, copy it to the new drive first: they will be recognized there.")
        }
        .toolbar {
            Button("Sync", systemImage: "arrow.triangle.2.circlepath") { Task { await model.refresh(playlist.id) } }
                .labelStyle(.titleAndIcon)
                .help("Fetches the tracks added since last time and looks for the files again")
                .keyboardShortcut("r")
                .disabled(isOffline || model.refreshing.contains(playlist.id))
        }
    }

    private func showsChecks(_ tally: Tally) -> Bool { model.settings.soulseek.enabled && tally.missing > 0 }

    private func canDownload(_ entry: TrackEntry, held: Set<String>) -> Bool {
        entry.exclusion == nil && entry.state == .missing && model.downloads[entry.id]?.isFinished != false && !held.contains(entry.id)
    }

    private func check(for entry: TrackEntry) -> Binding<Bool> {
        Binding {
            checked.contains(entry.id) && canDownload(entry, held: playlist.heldIDs)
        } set: { on in
            if on { checked.insert(entry.id) } else { checked.remove(entry.id) }
        }
    }

    private func downloadBar(visible: [TrackEntry]) -> some View {
        let held = playlist.heldIDs
        let available = visible.filter { canDownload($0, held: held) }
        let chosen = playlist.entries.filter { checked.contains($0.id) && canDownload($0, held: held) }
        return HStack {
            Toggle("Select all", isOn: Binding {
                !available.isEmpty && available.allSatisfy { checked.contains($0.id) }
            } set: { on in
                if on { checked.formUnion(available.map(\.id)) } else { checked.subtract(available.map(\.id)) }
            })
            .toggleStyle(.checkbox)
            .disabled(available.isEmpty)
            .help("Ticks the missing tracks shown")
            Spacer()
            BlacklistMenu(playlist: playlist) {
                model.blacklist(chosen, onlyIn: $0)
                checked = []
            }
            .fixedSize()
            .disabled(chosen.isEmpty)
            .help("Stop downloading the ticked tracks")
            Button(chosen.isEmpty ? "Download Selection" : "Download Selection (\(chosen.count))",
                   systemImage: "arrow.down.circle") {
                for entry in chosen { model.downloadTrack(entry, in: playlist.id) }
                checked = []
            }
            .disabled(chosen.isEmpty || model.slskdStatus != .running)
            .help(model.slskdStatus == .running ? "Download the ticked tracks from Soulseek"
                : "Soulseek is not connected: check the settings")
        }
    }

    private func header(_ tally: Tally, visible: [TrackEntry], isOffline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Artwork(track: playlist.entries.first?.track, size: 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text(playlist.name).font(.title.bold()).lineLimit(2)
                    Text(summary(tally)).foregroundStyle(.secondary)
                    ProgressView(value: Double(tally.done), total: Double(max(tally.wanted, 1)))
                        .accessibilityLabel("Filed tracks")
                    if let status = syncStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                }
            }
            HStack(spacing: 10) {
                folderChip(icon: "tray.and.arrow.down", title: L("Collects from"),
                           value: URL(fileURLWithPath: model.settings.inbox).lastPathComponent)
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                destinationMenu.disabled(isOffline)
                Toggle("Extended versions", isOn: Binding { playlist.prefersExtended == true } set: { model.setPrefersExtended($0, for: playlist.id) })
                    .toggleStyle(.checkbox)
                    .help("Looks for the “extended” version of each track first, then the normal version")
                Spacer()
                if model.isScanning { ProgressView().controlSize(.small).help("Looking for files…") }
            }
            if !isOffline { RekordboxBar(playlist: playlist) }
            if isOffline, !model.deniedIDs.contains(playlist.id), let destination = playlist.destination {
                HStack {
                    Label("Offline: “\(destination.volumeName)” is not plugged in. You can search and download, everything will be filed when it returns.",
                          systemImage: "externaldrive.badge.xmark").font(.callout).foregroundStyle(.orange).lineLimit(3)
                    Button("Lost the drive?") { confirmsLostKey = true }.controlSize(.small)
                }
            }
            if model.deniedIDs.contains(playlist.id) {
                notice(L("macOS prevents CratePrep from reading this drive. Allow access in System Settings › Privacy & Security › Files & Folders."))
            } else if tally.missing + tally.active > 0, playlist.destination != nil, !isOffline {
                let isShort = model.isShortOfSpace(playlist)
                Label(model.spaceSummary(for: [playlist]) + (isShort ? ". " + L("The drive will be too small.") : ""),
                      systemImage: isShort ? "exclamationmark.triangle" : "internaldrive")
                    .font(.caption).foregroundStyle(isShort ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(2)
                    .help(isShort ? "Every playlist on this drive is counted" : "Estimate based on the duration of the tracks")
            }
            if let sources = playlist.sources { SourcesBar(playlist: playlist, sources: sources) }
            ForEach(model.syncReports[playlist.id]?.failures ?? [], id: \.self) { notice(L("Sync failed. \($0)")) }
            if tally.doubts > 0, filter != .duplicates {
                HStack {
                    notice(L("\(tally.doubts) tracks on hold: possible duplicates. Settle them before downloading."))
                    Button("Review") { filter = .duplicates }.controlSize(.small)
                }
            }
            if model.inboxUnreadable {
                notice(L("CratePrep cannot read the watched folder. Allow access in System Settings › Privacy & Security › Files & Folders, or choose another one in the app's settings."))
            }
            ForEach(truncated, id: \.self) { notice($0) }
            Picker("Filter", selection: $filter) {
                ForEach(Filter.allCases.filter { ($0 != .duplicates || playlist.isMaster) && ($0 != .excluded || tally.excluded > 0 || filter == .excluded) }, id: \.self) { Text($0.label(tally)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if showsChecks(tally), filter != .duplicates { downloadBar(visible: visible) }
        }
        .padding(20)
    }

    private var syncStatus: String? {
        if model.refreshing.contains(playlist.id) { return L("Syncing…") }
        guard let date = playlist.lastSync else { return nil }
        let when = L("Synced \(date.formatted(.relative(presentation: .named)))")
        return model.syncReports[playlist.id].map { "\(when) · \($0.summary)" } ?? when
    }

    /// One message per playlist that its service does not show in full.
    private var truncated: [String] {
        let lists = playlist.sources?.map { (name: L("“\($0.name)”"), url: Optional($0.url), announced: $0.announcedCount, count: $0.tracks.count) }
            ?? [(name: L("this playlist"), url: playlist.url, announced: playlist.announcedCount, count: playlist.entries.count)]
        return lists.compactMap { list in
            guard let announced = list.announced, announced > list.count, let service = MusicService(host: list.url?.host()) else { return nil }
            if service == .spotify {
                return L("Spotify only shows the first 100 tracks publicly: \(list.count) read out of \(announced) for \(list.name). Split it into playlists of 100 tracks and combine them into a master playlist.")
            }
            return L("\(service.label) announces \(announced) tracks for \(list.name), but only provides \(list.count) (music videos or unavailable tracks excluded).")
        }
    }

    private func summary(_ tally: Tally) -> String {
        var parts = [L("\(tally.done) of \(tally.wanted) filed")]
        if tally.excluded > 0 { parts.append(L("\(tally.excluded) excluded")) }
        if tally.active > 0 { parts.append(L("\(tally.active) waiting")) }
        if let curator = playlist.curator { parts.append(L("by \(curator)")) }
        return parts.joined(separator: " · ")
    }

    private func notice(_ text: String) -> some View {
        // No `fixedSize`: measured at the minimum width, the text would make the whole window overflow.
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
            .lineLimit(4).help(text)
    }

    private func folderChip(icon: String, title: String, value: String, prominent: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(prominent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .overlay { if prominent { RoundedRectangle(cornerRadius: 10).strokeBorder(.tint) } }
    }

    private var destinationMenu: some View {
        Menu {
            ForEach(model.volumes) { volume in
                let folder = model.suggestedFolder(on: volume, for: playlist)
                Button("\(volume.name) › \(folder.lastPathComponent)", systemImage: "externaldrive") {
                    model.setDestination(folder, for: playlist.id)
                }
            }
            Button("Choose a Folder…", systemImage: "folder") { model.chooseDestination(for: playlist) }
            if let folder = playlist.destination?.resolve(), FileManager.default.fileExists(atPath: folder.path) {
                Divider()
                Button("Show in Finder") { NSWorkspace.shared.open(folder) }
            }
        } label: {
            if let destination = playlist.destination {
                let connected = destination.resolve() != nil
                folderChip(icon: connected ? "externaldrive.fill" : "externaldrive.badge.xmark",
                           title: connected ? L("Files into") : L("Waiting for the drive"), value: destination.displayPath)
            } else {
                folderChip(icon: "externaldrive.badge.plus", title: L("Files into"), value: L("Choose the folder…"), prominent: true)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
    }
}

private struct TrackRow: View {
    @Environment(AppModel.self) private var model
    @State private var isTargeted = false
    var number: Int
    var entry: TrackEntry
    var playlist: Playlist
    var isNew: Bool
    var isHeld: Bool
    /// The drive is unplugged: the filed file is out of reach.
    var isOffline: Bool
    var showDoubt: () -> Void
    /// Absent when there is nothing to download in the playlist.
    var check: Binding<Bool>?
    var canCheck: Bool

    var body: some View {
        HStack(spacing: 12) {
            if let check {
                // Stays invisible on the other rows, to keep the columns aligned.
                Toggle("Select \(entry.track.title)", isOn: check)
                    .toggleStyle(.checkbox).labelsHidden()
                    .opacity(canCheck ? 1 : 0).disabled(!canCheck).accessibilityHidden(!canCheck)
            }
            Text("\(number)").monospacedDigit().foregroundStyle(.tertiary).frame(width: 30, alignment: .trailing)
            Artwork(track: entry.track, size: 40).opacity(isExcluded || isUnreachable ? 0.4 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.track.title).lineLimit(1).foregroundStyle(isExcluded || isUnreachable ? .secondary : .primary)
                    if entry.isLossless { LosslessIcon() }
                    if entry.isExtended == true { Text("Extended").font(.caption2).foregroundStyle(.secondary) }
                    if isNew, !isExcluded {
                        Text("New").font(.caption2.bold()).foregroundStyle(.tint)
                            .padding(.horizontal, 6).padding(.vertical, 1).background(.tint.opacity(0.15), in: .capsule)
                    }
                }
                Text(entry.track.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                detail
            }
            Spacer(minLength: 12)
            status
            if let duration = entry.track.duration {
                Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .background { if isTargeted { RoundedRectangle(cornerRadius: 8).fill(.tint.opacity(0.18)) } }
        .contentShape(.rect)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            model.assign(url, to: entry, in: playlist.id)
            return true
        } isTargeted: { isTargeted = $0 }
        .contextMenu {
            if canAssign, model.settings.soulseek.enabled, !isHeld { Button("Manual Search…") { openSearch() } }
            if canAssign { Button("Choose File…") { model.chooseFile(for: entry, in: playlist.id) } }
            if entry.state != .missing {
                Button(isPlaying ? "Stop Preview" : "Play Preview") { model.listen(to: entry, in: playlist.id) }.disabled(isUnreachable)
                Button("Show in Finder") { model.reveal(entry, in: playlist.id) }.disabled(isUnreachable)
            }
            if entry.state.isFiled, entry.exclusion == nil {
                if model.settings.soulseek.enabled { Button("Replace With Another File…") { openSearch() }.disabled(isOffline) }
                Button("Rebuild File (format, tags, cover)") { model.rebuild(entry, in: playlist.id) }.disabled(isOffline)
            }
            Divider()
            switch entry.exclusion {
            case .blacklisted, .blacklistedHere: Button("Remove From Blacklist") { restore() }
            case .elsewhere: Button("File Here Too") { restore() }
            case nil: EmptyView()
            }
            if entry.exclusion != .blacklisted, entry.exclusion != .blacklistedHere {
                BlacklistMenu(playlist: playlist) { model.blacklist([entry], onlyIn: $0) }
            }
        }
    }

    private func openSearch() { model.manualSearch = ManualSearch(entry: entry, playlistID: playlist.id) }

    private func restore() {
        switch entry.exclusion {
        case .blacklisted: model.unblacklist(entry.track, alsoKnownAs: entry.songIDs)
        case .blacklistedHere: model.unblacklist(entry.track, alsoKnownAs: entry.songIDs, onlyIn: playlist.id)
        case .elsewhere: model.allowCopy(entry, in: playlist.id)
        case nil: break
        }
    }

    private var isUnreachable: Bool { isOffline && entry.state.isFiled }

    private var isPlaying: Bool { model.preview.playing == EntryKey(playlist: playlist.id, entry: entry.id).id }

    private var isRefused: Bool { entry.exclusion == .blacklisted || entry.exclusion == .blacklistedHere }

    private var isExcluded: Bool { entry.exclusion != nil && !entry.state.isFiled }

    private var canAssign: Bool {
        if entry.exclusion != nil { return false }
        return switch entry.state {
        case .done, .processing: false
        default: true
        }
    }

    @ViewBuilder private var detail: some View {
        switch entry.state {
        case .review(let path, _, let reason):
            Text("\(reason) · \((path as NSString).lastPathComponent)").font(.caption).foregroundStyle(.orange).lineLimit(1).help(path)
        case .failed(let path, _, let message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2).help(path)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var status: some View {
        if isExcluded, let exclusion = entry.exclusion {
            HStack(spacing: 8) {
                switch exclusion {
                case .blacklisted: Label("Blacklist", systemImage: "nosign").foregroundStyle(.secondary)
                case .blacklistedHere: Label("Blacklist of this playlist", systemImage: "nosign").foregroundStyle(.secondary)
                case .elsewhere(let name): Label("In \(name)", systemImage: "square.on.square").foregroundStyle(.secondary).lineLimit(1)
                }
                Button(isRefused ? "Allow Again" : "File Here Too") { restore() }.controlSize(.small)
            }
            .font(.callout)
        } else if isHeld, !entry.state.isFiled {
            Button("Duplicate?", systemImage: "square.on.square") { showDoubt() }
                .controlSize(.small).help("On hold: first say whether it is a duplicate")
        } else {
            stateView
        }
    }

    private var searchButton: some View {
        Button("Manual search", systemImage: "magnifyingglass", action: openSearch)
            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Choose a file yourself on Soulseek")
    }

    private func downloadView(_ item: DownloadItem) -> some View {
        HStack(spacing: 6) {
            DownloadStatusView(item: item) { model.cancelDownload(entry.id) } retry: { model.downloads.retry(entry.id) }
            if item.failure != nil { searchButton }
        }
    }

    @ViewBuilder private var stateView: some View {
        switch entry.state {
        case .missing:
            if let item = model.downloads[entry.id] {
                downloadView(item)
            } else if model.settings.soulseek.enabled {
                HStack(spacing: 6) {
                    Text("Missing").font(.callout).foregroundStyle(.tertiary)
                    Button("Find", systemImage: "arrow.down.circle") {
                        model.downloadTrack(entry, in: playlist.id)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Download from Soulseek")
                    searchButton
                    BlacklistMenu(playlist: playlist) { model.blacklist([entry], onlyIn: $0) }
                        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Stop downloading this track")
                }
            } else {
                Text("Missing").font(.callout).foregroundStyle(.tertiary)
            }
        case .review:
            HStack(spacing: 6) {
                Button(isPlaying ? "Stop" : "Listen", systemImage: isPlaying ? "stop.fill" : "play.fill") { model.listen(to: entry, in: playlist.id) }
                    .labelStyle(.iconOnly).help("Play a 30-second preview")
                Button("No") { model.reject(entry, in: playlist.id) }
                    .help(model.settings.soulseek.blocksFakeSenders ? entry.fake.map { L("Also blocks \($0.username)") } ?? "" : "")
                Button("That's the One") { model.accept(entry, in: playlist.id) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        case .ready:
            Label(playlist.destination == nil ? "Found" : isOffline ? "Waiting for the drive" : "Waiting", systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case .processing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Filing…").font(.callout).foregroundStyle(.secondary)
            }
        case .done:
            if entry.replaces != nil, let item = model.downloads[entry.id], item.phase != .done {
                downloadView(item).help("Replacement in progress")
            } else if let report = entry.currentReport, report.hasProblem {
                Label("Needs attention", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).help(report.summary)
            } else {
                Label("Filed", systemImage: "checkmark.circle.fill").font(.callout)
                    .foregroundStyle(isOffline ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.green))
            }
        case .failed:
            HStack(spacing: 6) {
                Button("Ignore This File") { model.reject(entry, in: playlist.id) }
                Button("Try Again") { model.retry(entry, in: playlist.id) }
            }
            .controlSize(.small)
        }
    }
}

private struct DownloadStatusView: View {
    var item: DownloadItem
    var cancel: () -> Void
    var retry: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if item.phase == .downloading {
                ProgressView(value: item.fraction).frame(width: 70)
                Text(item.fraction, format: .percent.precision(.fractionLength(0))).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Text(item.shortStatus).font(.callout).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(item.failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .frame(maxWidth: 240, alignment: .trailing).help(item.shortStatus)
            }
            if item.failure != nil {
                Button("Try Again", systemImage: "arrow.clockwise", action: retry).labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            Button(item.isFinished ? "Close" : "Cancel", systemImage: "xmark.circle", action: cancel)
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
        }
    }
}

/// Rejects tracks everywhere, or in a single playlist (whose identifier is then given).
private struct BlacklistMenu: View {
    var playlist: Playlist
    var refuse: (String?) -> Void

    var body: some View {
        Menu("Blacklist", systemImage: "nosign") {
            Button("In All Playlists") { refuse(nil) }
            Button("Only in “\(playlist.name)”") { refuse(playlist.id) }
        }
    }
}
