import CratePrepCore
import SwiftUI

/// Space used on a drive, by playlist and by purpose.
struct StorageBar: View {
    var usage: KeyUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(usage.parts) { part in
                        Rectangle().fill(color(part))
                            // A small part remains visible.
                            .frame(width: max(3, geometry.size.width * share(part.bytes)))
                            .help("\(part.name): \(Self.size(part.bytes))")
                    }
                    Rectangle().fill(.quaternary).help("Free: \(Self.size(usage.free))")
                }
            }
            .frame(height: 20)
            .clipShape(.rect(cornerRadius: 6))
            .accessibilityHidden(true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(usage.parts) { legend(AnyShapeStyle(color($0)), $0.name, $0.bytes) }
                legend(AnyShapeStyle(.quaternary), L("Free"), usage.free)
            }
        }
    }

    private func legend(_ style: AnyShapeStyle, _ name: String, _ bytes: Int64) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(style).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).lineLimit(1)
                Text(Self.size(bytes)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private func share(_ bytes: Int64) -> Double { usage.total > 0 ? Double(bytes) / Double(usage.total) : 0 }

    private func color(_ part: KeyUsage.Part) -> Color {
        switch part.kind {
        case .playlist:
            let palette: [Color] = [.crate, .blue, .purple, .teal, .pink, .indigo]
            let playlists = usage.parts.filter { if case .playlist = $0.kind { true } else { false } }
            return palette[(playlists.firstIndex(of: part) ?? 0) % palette.count]
        case .otherMusic: return .yellow
        case .rekordbox: return .green
        case .trash: return .brown
        case .other: return .gray
        }
    }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}

/// Changes the name of a drive without erasing anything.
struct RenameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var volume: ExternalVolume
    var disk: KeyDisk

    var body: some View {
        let label = disk.name(for: name)
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename “\(volume.name)”").font(.title2.bold())
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).labelsHidden()
            Text(label != name && !label.isEmpty ? "Will be written “\(label)”." : "Nothing is erased. Your playlists and backups follow.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") {
                    Task { await model.rename(volume, disk, to: name) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(label.isEmpty || label == volume.name || model.isBusy(volume))
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear { name = volume.name }
    }
}

/// Prepares a blank drive: everything is erased, then the playlist folders are recreated.
struct FormatSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var typed = ""
    @State private var restores = true
    @State private var added: Set<String> = []
    var volume: ExternalVolume
    var disk: KeyDisk

    var body: some View {
        let playlists = model.playlists(on: volume), free = model.playlists.filter { $0.destination == nil }
        let backup = model.backups.backups.first { $0.source.isVolume(volume) && $0.lastSuccess != nil }
        let label = KeyDisk.label(name)
        VStack(alignment: .leading, spacing: 16) {
            Text("Format “\(volume.name)”").font(.title2.bold())
            Label {
                Text(disk.volumes.count > 1
                    ? "Everything on this \(StorageBar.size(disk.size)) disk will be permanently erased, including its other volumes: \(disk.volumes.joined(separator: ", "))."
                    : "Everything on this \(StorageBar.size(disk.size)) disk will be permanently erased.")
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                .fixedSize(horizontal: false, vertical: true)
            ForEach(warnings(playlists, backup), id: \.self) { text in
                Label(text, systemImage: "info.circle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Form {
                TextField("New name", text: $name)
                if label != name, !label.isEmpty { Text("Will be written “\(label)”").font(.caption).foregroundStyle(.secondary) }
                if backup != nil { Toggle("Put the tracks back from the backup", isOn: $restores) }
                ForEach(free) { playlist in
                    Toggle("Also file “\(playlist.name)” on it", isOn: Binding { added.contains(playlist.id) } set: { on in
                        if on { added.insert(playlist.id) } else { added.remove(playlist.id) }
                    })
                }
                TextField("To confirm, type “\(volume.name)”", text: $typed)
            }
            Text("FAT32 format with an MBR table, readable by every player.").font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                // No Return shortcut: erasing requires a real click.
                Button("Erase Everything and Format", role: .destructive) {
                    let restored = restores ? backup?.id : nil
                    Task { await model.format(volume, disk, name: label, adding: added, restoring: restored) }
                    dismiss()
                }
                .tint(.red)
                .disabled(typed != volume.name || label.isEmpty || model.isBusy(volume))
            }
        }
        .padding(24)
        .frame(width: 580)
        .onAppear { name = volume.name }
    }

    private func warnings(_ playlists: [Playlist], _ backup: Backup?) -> [String] {
        var result: [String] = []
        let filed = playlists.flatMap(\.entries).filter(\.state.isFiled).count
        if !playlists.isEmpty { result.append(L("Folders recreated: \(playlists.map(\.name).formatted(.list(type: .and))).")) }
        if filed > 0 {
            if let date = backup?.lastSuccess {
                let when = date.formatted(.relative(presentation: .named))
                result.append(model.hasFiled ? L("\(filed) tracks are filed on it. Last backup \(when), and tracks have been filed since.")
                    : L("\(filed) tracks are filed on it. Last backup \(when)."))
            } else {
                result.append(L("\(filed) tracks are filed on it, without a backup: they will have to be collected again."))
            }
        }
        for copy in model.backups.backups where copy.target.isVolume(volume) {
            result.append(L("This disk contains the backup of “\(copy.source.volumeName)”: it will be lost."))
        }
        return result
    }
}
