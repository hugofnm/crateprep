import CratePrepCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("Dossier surveillé") {
                    HStack {
                        Text(short(model.settings.inbox)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Modifier…") {
                            if let path = pick("Quel dossier surveiller ?") { model.settings.inbox = path }
                        }
                    }
                }
                Toggle("Mettre l'original à la corbeille une fois rangé", isOn: $model.settings.trashOriginals)
            } header: {
                Text("Récupération")
            } footer: {
                Text("Les fichiers qui correspondent à une playlist sont rangés dès leur arrivée dans ce dossier. Les autres ne sont jamais touchés.")
            }
            Section {
                ForEach(model.settings.libraryFolders, id: \.self) { path in
                    LabeledContent(short(path)) {
                        Button("Retirer", systemImage: "minus.circle") { model.settings.libraryFolders.removeAll { $0 == path } }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                Button("Ajouter un dossier…") {
                    if let path = pick("Où chercher les morceaux que tu as déjà ?"), !model.settings.libraryFolders.contains(path) {
                        model.settings.libraryFolders.append(path)
                    }
                }
            } header: {
                Text("Morceaux déjà sur ce Mac")
            } footer: {
                Text("Ces fichiers sont copiés vers la clé, les originaux ne bougent pas.")
            }
            SoulseekSettingsSection()
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    private func pick(_ message: String) -> String? {
        let panel = AppModel.folderPanel(message: message)
        return panel.runModal() == .OK ? panel.url?.standardizedFileURL.path : nil
    }
}

private struct SoulseekSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            Toggle("Activer Soulseek", isOn: $model.settings.soulseek.enabled)
                .onChange(of: model.settings.soulseek.enabled) { _, on in
                    if on { Task { await model.startSlskd() } } else { model.stopSlskd() }
                }
            if model.settings.soulseek.enabled {
                LabeledContent("Identifiant") {
                    TextField("Nom d'utilisateur Soulseek", text: $model.settings.soulseek.username)
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                }
                LabeledContent("Mot de passe") {
                    SecureField("Mot de passe Soulseek", text: $model.settings.soulseek.password)
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                }
                SlskdStatusRow()
                LabeledContent("Formats préférés") {
                    FormatPreferenceView(formats: $model.settings.soulseek.preferredFormats)
                }
                LabeledContent("Débit minimum (lossy)") {
                    Picker("", selection: $model.settings.soulseek.minBitrate) {
                        Text("128 kbps").tag(128)
                        Text("192 kbps").tag(192)
                        Text("256 kbps").tag(256)
                        Text("320 kbps").tag(320)
                    }
                    .labelsHidden().frame(width: 120)
                }
                Toggle("Télécharger automatiquement les manquants", isOn: $model.settings.soulseek.autoDownload)
            }
        } header: {
            Text("Soulseek")
        } footer: {
            Text("Télécharge les morceaux manquants via le réseau Soulseek. Crée un compte sur [slsknet.org](https://www.slsknet.org/news/node/1) si tu n'en as pas.")
        }
    }
}

private struct SlskdStatusRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            switch model.slskdStatus {
            case .stopped:
                Image(systemName: "circle").foregroundStyle(.tertiary)
                Text("Arrêté").foregroundStyle(.secondary)
                Button("Démarrer") { Task { await model.startSlskd() } }
            case .notInstalled:
                Image(systemName: "arrow.down.circle").foregroundStyle(.orange)
                Text("Moteur non installé").foregroundStyle(.secondary)
                Button("Installer") { Task { await model.installSlskd() } }
                    .disabled(model.slskdInstalling)
            case .installing(let message):
                ProgressView().controlSize(.small)
                Text(message.isEmpty ? "Installation…" : message).foregroundStyle(.secondary)
            case .starting:
                ProgressView().controlSize(.small)
                Text("Démarrage…").foregroundStyle(.secondary)
            case .running:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Connecté").foregroundStyle(.secondary)
                Button("Redémarrer") { Task { await model.restartSlskd() } }
            case .error(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(message).foregroundStyle(.red).lineLimit(4).textSelection(.enabled)
                Button("Réessayer") { Task { await model.startSlskd() } }
            }
        }
    }
}

private struct FormatPreferenceView: View {
    @Binding var formats: [AudioPreference]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(formats) { format in
                HStack(spacing: 8) {
                    Text(format.label)
                        .frame(width: 80, alignment: .leading)
                    Button("Monter", systemImage: "chevron.up") { move(format, by: -1) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(formats.first == format)
                    Button("Descendre", systemImage: "chevron.down") { move(format, by: 1) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(formats.last == format)
                    Button("Retirer", systemImage: "minus.circle") { formats.removeAll { $0 == format } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            let available = AudioPreference.allCases.filter { !formats.contains($0) }
            if !available.isEmpty {
                Menu("Ajouter…") {
                    ForEach(available) { format in
                        Button(format.label) { formats.append(format) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private func move(_ format: AudioPreference, by offset: Int) {
        guard let index = formats.firstIndex(of: format) else { return }
        let target = index + offset
        guard formats.indices.contains(target) else { return }
        formats.swapAt(index, target)
    }
}
