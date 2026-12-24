import CratePrepCore
import SwiftUI

/// Espace occupé sur une clé, par playlist et par usage.
struct StorageBar: View {
    var usage: KeyUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(usage.parts) { part in
                        Rectangle().fill(color(part))
                            // Une petite part reste visible.
                            .frame(width: max(3, geometry.size.width * share(part.bytes)))
                            .help("\(part.name) : \(Self.size(part.bytes))")
                    }
                    Rectangle().fill(.quaternary).help("Libre : \(Self.size(usage.free))")
                }
            }
            .frame(height: 20)
            .clipShape(.rect(cornerRadius: 6))
            .accessibilityHidden(true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(usage.parts) { legend(AnyShapeStyle(color($0)), $0.name, $0.bytes) }
                legend(AnyShapeStyle(.quaternary), "Libre", usage.free)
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

/// Change le nom d'une clé sans rien effacer.
struct RenameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var volume: ExternalVolume
    var disk: KeyDisk

    var body: some View {
        let label = disk.name(for: name)
        VStack(alignment: .leading, spacing: 16) {
            Text("Renommer « \(volume.name) »").font(.title2.bold())
            TextField("Nom", text: $name).textFieldStyle(.roundedBorder).labelsHidden()
            Text(label != name && !label.isEmpty ? "Sera écrit « \(label) »." : "Rien n'est effacé. Tes playlists et tes sauvegardes suivent.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Renommer") {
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

/// Prépare une clé vierge : tout est effacé, puis les dossiers des playlists sont recréés.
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
            Text("Formater « \(volume.name) »").font(.title2.bold())
            Label {
                Text("Tout ce que contient ce disque de \(StorageBar.size(disk.size)) sera effacé définitivement\(disk.volumes.count > 1 ? ", y compris ses autres volumes : \(disk.volumes.joined(separator: ", "))" : "").")
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                .fixedSize(horizontal: false, vertical: true)
            ForEach(warnings(playlists, backup), id: \.self) { text in
                Label(text, systemImage: "info.circle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Form {
                TextField("Nouveau nom", text: $name)
                if label != name, !label.isEmpty { Text("Sera écrit « \(label) »").font(.caption).foregroundStyle(.secondary) }
                if backup != nil { Toggle("Remettre les morceaux depuis la sauvegarde", isOn: $restores) }
                ForEach(free) { playlist in
                    Toggle("Y ranger aussi « \(playlist.name) »", isOn: Binding { added.contains(playlist.id) } set: { on in
                        if on { added.insert(playlist.id) } else { added.remove(playlist.id) }
                    })
                }
                TextField("Pour confirmer, écris « \(volume.name) »", text: $typed)
            }
            Text("Format FAT32 avec une table MBR, lisible sur toutes les platines.").font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                // Pas de raccourci Entrée : effacer demande un vrai clic.
                Button("Tout effacer et formater", role: .destructive) {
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
        if !playlists.isEmpty { result.append("Dossiers recréés : \(playlists.map(\.name).formatted(.list(type: .and).locale(Locale(identifier: "fr_FR")))).") }
        if filed > 0 {
            if let date = backup?.lastSuccess {
                result.append("\(filed > 1 ? "\(filed) morceaux y sont rangés" : "1 morceau y est rangé"). Dernière sauvegarde \(date.formatted(.relative(presentation: .named)))\(model.hasFiled ? ", et des morceaux ont été rangés depuis" : "").")
            } else {
                result.append("\(filed > 1 ? "\(filed) morceaux y sont rangés" : "1 morceau y est rangé"), sans sauvegarde : il faudra les récupérer à nouveau.")
            }
        }
        for copy in model.backups.backups where copy.target.isVolume(volume) {
            result.append("Ce disque contient la sauvegarde de « \(copy.source.volumeName) » : elle sera perdue.")
        }
        return result
    }
}
