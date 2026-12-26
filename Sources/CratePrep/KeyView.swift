import CratePrepCore
import SwiftUI

/// State of the filed files and backups of the drive.
struct KeyView: View {
    static let selectionID = "key"

    @Environment(AppModel.self) private var model
    @State private var showsAdd = false
    @State private var toRemove: Backup?
    @State private var toRestore: Backup?

    private struct Problem: Identifiable {
        var entry: TrackEntry
        var report: FileReport
        var playlist: Playlist
        var id: String { EntryKey(playlist: playlist.id, entry: entry.id).id }
    }

    var body: some View {
        let problems = model.playlists.flatMap { playlist in
            playlist.entries.compactMap { entry in
                entry.currentReport.flatMap { $0.hasProblem ? Problem(entry: entry, report: $0, playlist: playlist) : nil }
            }
        }
        List {
            if model.volumes.isEmpty { Section { Text("No drive plugged in").foregroundStyle(.secondary) } }
            ForEach(model.volumes) { KeySection(volume: $0, isReadOnly: false) }
            ForEach(model.readOnlyVolumes) { KeySection(volume: $0, isReadOnly: true) }
            Section {
                if model.backups.backups.isEmpty {
                    Text("No backups. Choose a folder on the Mac, a network share or a second drive.").foregroundStyle(.secondary)
                }
                ForEach(model.backups.backups) { backup in
                    BackupRow(backup: backup) { toRemove = backup } restore: { toRestore = backup }
                }
            } header: {
                HStack {
                    Text("Backups")
                    Spacer()
                    Button("Add…", systemImage: "plus") { showsAdd = true }.controlSize(.small)
                }
            } footer: {
                Text("The copy runs when the app opens, when the drive is plugged in, then after each filing. Nothing runs while the app is closed. Whatever disappears from the drive is kept in “\(FolderMirror.retiredFolder)”.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                inspection(problems.count)
                ForEach(problems) { ProblemRow(entry: $0.entry, report: $0.report, playlist: $0.playlist) }
            } header: {
                Text("File check")
            }
        }
        .listStyle(.inset)
        .navigationTitle("USB drive")
        .sheet(isPresented: $showsAdd) { BackupSheet() }
        .sheet(item: $toRestore) { RestoreSheet(backup: $0) }
        .confirmationDialog("Stop this backup?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { backup in
            Button("Stop Backup", role: .destructive) { model.backups.remove(backup.id) }
        } message: { _ in
            Text("The files already copied stay in place.")
        }
    }

    private func inspection(_ problems: Int) -> some View {
        let filed = model.playlists.flatMap(\.entries).filter(\.state.isFiled)
        let checked = filed.filter { $0.currentReport != nil }.count
        let left = model.inspectionQueue.count, total = model.inspectionTotal
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if left > 0 {
                    Text("Checking: \(total - left) of \(total)").monospacedDigit()
                    ProgressView(value: Double(total - left), total: Double(max(total, 1)))
                } else {
                    Text(checked == 0 ? "No files checked" : problems == 0 ? "No problems found" : "\(problems) files need attention")
                    Text("\(checked) checked out of \(filed.count): damaged files, missing covers, fake lossless, long silences").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if left > 0 {
                Button("Stop") { model.stopInspection() }
            } else {
                Button("Check Everything") { model.inspectAll() }
                    .disabled(!model.playlists.contains { !model.isOffline($0) && $0.entries.contains(where: \.state.isFiled) })
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ProblemRow: View {
    @Environment(AppModel.self) private var model
    var entry: TrackEntry
    var report: FileReport
    var playlist: Playlist

    var body: some View {
        let isOffline = model.isOffline(playlist)
        HStack(spacing: 12) {
            Artwork(track: entry.track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(entry.track.title) · \(entry.track.artist)").lineLimit(1)
                Text(report.summary).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            Spacer()
            Group {
                if report.isDamaged || report.doubt != nil || report.hasCover {
                    Button("Replace…") { model.manualSearch = ManualSearch(entry: entry, playlistID: playlist.id) }
                        .disabled(!model.settings.soulseek.enabled || entry.exclusion != nil)
                } else {
                    Button("Add Cover") { model.rebuild(entry, in: playlist.id) }
                }
                Button("Keep As Is") { model.acceptReport(entry, in: playlist.id) }
            }
            .controlSize(.small).disabled(isOffline)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Play Preview") { model.listen(to: entry, in: playlist.id) }.disabled(isOffline)
            Button("Show in Finder") { model.reveal(entry, in: playlist.id) }.disabled(isOffline)
        }
    }
}

private struct BackupRow: View {
    @Environment(AppModel.self) private var model
    var backup: Backup
    var remove: () -> Void
    var restore: () -> Void

    var body: some View {
        let phase = model.backups.phases[backup.id]
        HStack(spacing: 12) {
            Image(systemName: backup.remoteURL != nil ? "externaldrive.connected.to.line.below" : backup.target.volumePath == "/" ? "folder" : "externaldrive")
                .font(.title2).foregroundStyle(.secondary).frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(backup.source.volumeName) → \(backup.target.displayPath)").lineLimit(1).truncationMode(.middle)
                if case .running(let fraction, let name) = phase {
                    ProgressView(value: fraction)
                    Text(name.isEmpty ? L("Comparing…") : name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(status(phase)).font(.caption).foregroundStyle(isProblem(phase) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(3)
                }
            }
            Spacer()
            if case .finished(let result) = phase, result.suspicious > 0 {
                Button("Remove Them Too") { model.backups.start(backup.id, allowsMassRemoval: true) }.controlSize(.small)
                    .help("Puts these files in “\(FolderMirror.retiredFolder)”")
            }
            Toggle("Automatic", isOn: Binding { backup.isAutomatic } set: { model.backups.setAutomatic($0, for: backup.id) })
                .toggleStyle(.checkbox).controlSize(.small)
            if model.backups.isRunning(backup.id) {
                Button("Stop") { model.backups.cancel(backup.id) }.controlSize(.small)
            } else {
                Button("Back Up") { model.backups.start(backup.id) }.controlSize(.small)
                Button("Restore…", action: restore).controlSize(.small).disabled(backup.lastSuccess == nil)
                    .help("Recreates the drive from this backup")
            }
            Button("Remove", systemImage: "minus.circle", action: remove).labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func isProblem(_ phase: BackupCenter.Phase?) -> Bool {
        switch phase {
        case .failed: true
        case .finished(let result): result.suspicious > 0
        default: false
        }
    }

    private func status(_ phase: BackupCenter.Phase?) -> String {
        let last = backup.lastSuccess.map { L("Last backup \($0.formatted(.relative(presentation: .named)))") } ?? L("Never backed up")
        switch phase {
        case .waiting: return L("Waiting")
        case .connecting: return L("Connecting to the share…")
        case .failed(let message): return "\(message) \(last)"
        case .finished(let result):
            if result.suspicious > 0 { return L("\(result.suspicious) files have disappeared from the drive. They remain in the backup.") }
            if result.copied + result.retired == 0 { return L("Up to date · \(last)") }
            var text = L("\(result.copied) files copied (\(result.bytes.formatted(.byteCount(style: .file))))")
            if result.retired > 0 { text += L(", \(result.retired) set aside") }
            return text
        case .running, nil: return last
        }
    }
}

/// The space of a drive, what remains to be settled before taking it away, its ejection and its formatting.
private struct KeySection: View {
    /// What makes a new measurement necessary.
    private struct Snapshot: Hashable { var url: URL, filed: Int, mounts: Int, isBusy: Bool }

    @Environment(AppModel.self) private var model
    @State private var usage: KeyUsage?
    @State private var disk: KeyDisk?
    @State private var isMeasuring = false
    @State private var needsMeasure = false
    @State private var showsFormat = false
    @State private var showsRename = false
    var volume: ExternalVolume
    var isReadOnly: Bool

    var body: some View {
        let playlists = model.playlists(on: volume)
        let snapshot = Snapshot(url: volume.url, filed: playlists.reduce(0) { $0 + Tally($1).done }, mounts: model.mountRevision, isBusy: model.isBusy(volume))
        // A read-only disk image, an installer for example, has no business here.
        if !isReadOnly || disk?.isErasable == true { section(playlists).task(id: snapshot) { await measure() } } else { Color.clear.frame(height: 0).task { await measure() } }
    }

    /// Only one read at a time: it can wait a long time for access to the drive to be allowed.
    private func measure() async {
        guard !isMeasuring else {
            needsMeasure = true
            return
        }
        isMeasuring = true
        defer { isMeasuring = false }
        repeat {
            needsMeasure = false
            let url = volume.url
            disk = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async { done.resume(returning: KeyDisk(volume: url)) }
            }
            if !isReadOnly, let new = await model.usage(of: volume) { usage = new }
        } while needsMeasure
    }

    private var facts: String {
        if usage == nil, disk == nil { return L("Reading the drive… macOS may ask for permission to access it.") }
        var parts: [String] = []
        if let usage { parts.append(L("\(StorageBar.size(usage.total - usage.free)) used of \(StorageBar.size(usage.total))")) }
        if let disk { parts.append(disk.fileSystem.replacingOccurrences(of: "MS-DOS ", with: "")) }
        return parts.joined(separator: " · ")
    }

    private func section(_ playlists: [Playlist]) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.fill").font(.title).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(volume.name).font(.headline)
                        Text(facts).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if let usage { StorageBar(usage: usage) }
                if let disk, !disk.isCompatible {
                    Label(isReadOnly ? "macOS cannot write to this drive." : "Some players will not read this drive: FAT32 with an MBR table works everywhere.",
                          systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 6)
            ForEach(playlists.isEmpty ? [] : KeyCheck(volume, model).lines) { line in
                HStack(spacing: 10) {
                    Image(systemName: line.level == .good ? "checkmark.circle.fill" : line.level == .info ? "info.circle" : "exclamationmark.triangle.fill")
                        .foregroundStyle(line.level == .good ? .green : line.level == .info ? .secondary : .orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(line.text)
                        if let detail = line.detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle) }
                    }
                }
                .padding(.vertical, 1)
            }
            HStack {
                if let step = model.formatting == volume.id ? L("Formatting…") : model.preparation {
                    ProgressView().controlSize(.small)
                    Text(step).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Rename…") { showsRename = true }
                    .disabled(isReadOnly || disk == nil || model.isBusy(volume))
                Button("Format…") { showsFormat = true }
                    .disabled(disk?.isErasable != true || model.isBusy(volume))
                    .help("Erases the drive and prepares it as FAT32 for your playlists")
                if !playlists.isEmpty {
                    Button("Check Everything and Back Up") { Task { await model.prepare(volume) } }.disabled(model.preparation != nil || model.formatting != nil)
                }
                Button("Eject", systemImage: "eject") { Task { await model.eject(volume) } }
                    .disabled(model.isBusy(volume))
                    .help(model.isBusy(volume) ? "Filing, a check or a backup is in progress" : "Ejects the drive")
            }
            .padding(.vertical, 4)
        } header: {
            Text(playlists.isEmpty ? "Drive plugged in" : "Ready to play?")
        }
        .sheet(isPresented: $showsRename) { if let disk { RenameSheet(volume: volume, disk: disk) } }
        .sheet(isPresented: $showsFormat) { if let disk { FormatSheet(volume: volume, disk: disk) } }
    }
}

/// Choice of the drive to recreate.
private struct RestoreSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var target: ExternalVolume?
    var backup: Backup

    var body: some View {
        let copy = backup.resolveTarget()
        let volumes = model.volumes.filter { volume in copy.map { !Backup.overlap($0, volume.url) } ?? true }
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore “\(backup.source.volumeName)”").font(.title2.bold())
            Picker("Copy to the drive", selection: $target) {
                Text(volumes.isEmpty ? "No drive plugged in" : "Choose…").tag(ExternalVolume?.none)
                ForEach(volumes) { Text($0.name).tag(Optional($0)) }
            }
            Text("The whole content of the backup is copied to it. Nothing is erased: a different file with the same name goes to “\(FolderMirror.retiredFolder)”. Your playlists and the backup will then use this drive.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") {
                    if let target, let key = Destination(folder: target.url) { model.backups.restore(backup.id, to: key) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(target == nil)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

/// Choice of the drive to back up and of where to copy it.
private struct BackupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var source: ExternalVolume?
    @State private var target: URL?

    var body: some View {
        let others = model.volumes.filter { $0 != source }
        VStack(alignment: .leading, spacing: 16) {
            Text("New backup").font(.title2.bold())
            Form {
                Picker("Drive to copy", selection: $source) {
                    if model.volumes.isEmpty { Text("No drive plugged in").tag(ExternalVolume?.none) }
                    ForEach(model.volumes) { Text($0.name).tag(Optional($0)) }
                }
                LabeledContent("Copy to") {
                    Menu(target.map(label) ?? L("Choose…")) {
                        ForEach(others) { volume in
                            Button("Drive \(volume.name)", systemImage: "externaldrive") { target = volume.url }
                        }
                        Button("Folder on the Mac or network share…", systemImage: "folder") {
                            let panel = AppModel.folderPanel(message: L("Where should the copy of the drive be kept?"))
                            if panel.runModal() == .OK, let url = panel.url, let source {
                                // The copy has its own folder, without mixing with the rest.
                                target = url.lastPathComponent == source.name ? url : url.appendingPathComponent(source.name, isDirectory: true)
                            }
                        }
                    }
                    .disabled(source == nil)
                }
            }
            Text("The whole drive is copied, rekordbox database included. On a second drive, files already present are not erased.")
                .font(.callout).foregroundStyle(.secondary)
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add", action: submit).keyboardShortcut(.defaultAction)
                    .disabled(source == nil || target == nil || problem != nil)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear { source = model.volumes.first { volume in model.playlists.contains { $0.destination?.volumeName == volume.name } } ?? model.volumes.first }
        .onChange(of: source) { target = nil }
    }

    private var problem: String? {
        guard let source, let target else { return nil }
        return Backup.overlap(source.url, target) ? L("The copy cannot be on the drive itself.") : nil
    }

    private func label(_ url: URL) -> String { Destination(folder: url)?.displayPath ?? url.path }

    private func submit() {
        guard let source, let target, let from = Destination(folder: source.url), let to = Destination(folder: target) else { return }
        // The folder of the copy does not exist yet: the share is read from its parent.
        let remote = Backup.remoteURL(of: URL(fileURLWithPath: to.volumePath))
        model.backups.add(Backup(source: from, target: to, remoteURL: remote))
        dismiss()
    }
}

extension FileReport {
    var summary: String {
        if isDamaged { return L("Damaged or incomplete file") }
        var parts: [String] = []
        if let doubt { parts.append(L("Probably fake lossless, \(doubt)")) }
        if !hasCover { parts.append(L("Missing cover")) }
        if hasLongSilence {
            let start = leadingSilence ?? 0, end = trailingSilence ?? 0
            if start >= 3 { parts.append(L("\(Int(start.rounded())) s of silence at the start")) }
            if end >= 6 { parts.append(L("\(Int(end.rounded())) s of silence at the end")) }
        }
        return parts.joined(separator: " · ")
    }
}
