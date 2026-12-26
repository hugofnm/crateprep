import CratePrepCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Fichiers", systemImage: "folder") { FilesSettings() }
            Tab("Soulseek", systemImage: "person.crop.circle") { AccountSettings() }
            Tab("Qualité", systemImage: "waveform") { QualitySettings() }
            Tab("Téléchargements", systemImage: "arrow.down.circle") { DownloadSettings() }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

@MainActor private func pick(_ message: String) -> String? {
    let panel = AppModel.folderPanel(message: message)
    return panel.runModal() == .OK ? panel.url?.standardizedFileURL.path : nil
}

private struct FolderPath: View {
    var path: String
    var body: some View {
        Text(short(path)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
    }
}

private struct FilesSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("Dossier surveillé") {
                    HStack {
                        FolderPath(path: model.settings.inbox)
                        Button("Modifier…") {
                            if let path = pick("Quel dossier surveiller ?") { model.settings.inbox = path }
                        }
                    }
                }
                Toggle("Mettre l'original à la corbeille une fois rangé", isOn: $model.settings.trashOriginals)
                Toggle("Synchroniser les playlists à l'ouverture", isOn: $model.settings.syncsOnLaunch)
                Toggle("Ranger une seule fois un morceau commun à plusieurs playlists", isOn: $model.settings.avoidsCopies)
            } header: {
                Text("Récupération")
            } footer: {
                Text("Les fichiers qui correspondent à une playlist sont rangés dès leur arrivée dans ce dossier. Les autres ne sont jamais touchés.")
            }
            Section {
                Toggle("Faire analyser les nouveaux morceaux par rekordbox", isOn: $model.settings.analysesAutomatically)
            } header: {
                Text("rekordbox")
            } footer: {
                Text("Pour les playlists liées à rekordbox. Quand le Mac est inactif, CratePrep ouvre rekordbox, lui fait importer le dossier, attend l'analyse, puis le referme et la copie sur la clé. Demande l'autorisation Accessibilité.")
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
        }
    }
}

private struct AccountSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Activer Soulseek", isOn: $model.settings.soulseek.enabled)
                    .onChange(of: model.settings.soulseek.enabled) { _, on in
                        if on { Task { await model.startSlskd() } } else { model.stopSlskd() }
                    }
                if model.settings.soulseek.enabled {
                    LabeledContent("Identifiant") {
                        TextField("Nom d'utilisateur Soulseek", text: $model.settings.soulseek.username)
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                    LabeledContent("Mot de passe") {
                        SecureField("Mot de passe Soulseek", text: $model.settings.soulseek.password)
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                    SlskdStatusRow()
                }
            } header: {
                Text("Compte")
            } footer: {
                Text("Télécharge les morceaux manquants via le réseau Soulseek. Crée un compte sur [slsknet.org](https://www.slsknet.org/news/node/1) si tu n'en as pas.")
            }
            if model.settings.soulseek.enabled {
                Section {
                    Toggle("Partager un dossier tampon", isOn: $model.settings.soulseek.sharesBuffer)
                    if model.settings.soulseek.sharesBuffer {
                        LabeledContent("Dossier tampon") {
                            HStack {
                                FolderPath(path: model.settings.soulseek.bufferFolder)
                                Button("Afficher") { NSWorkspace.shared.open(URL(fileURLWithPath: model.settings.soulseek.bufferFolder)) }
                                Button("Modifier…") {
                                    if let path = pick("Quel dossier tampon rendre public sur Soulseek ?") { model.settings.soulseek.bufferFolder = path }
                                }
                            }
                        }
                        Stepper(value: $model.settings.soulseek.bufferCount, in: 5...200, step: 5) {
                            LabeledContent("Fichiers au minimum", value: "\(model.settings.soulseek.bufferCount)")
                        }
                    }
                } header: {
                    Text("Dossier tampon")
                } footer: {
                    Text("Certains utilisateurs n'envoient rien à qui partage trop peu de fichiers. CratePrep complète ce dossier avec des clics de métronome ; tu peux y ajouter ce que tu veux, tout son contenu est public.")
                }
                Section {
                    Toggle("Partager les playlists de la clé USB", isOn: $model.settings.soulseek.sharesPlaylists)
                    if model.settings.soulseek.sharesPlaylists {
                        let names = model.sharedPlaylists.map(\.playlist.name)
                        LabeledContent("Partagées en ce moment") {
                            Text(names.isEmpty ? "Aucune" : names.joined(separator: ", ")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        }
                    }
                    LabeledContent("Dossier personnel") {
                        HStack {
                            if let path = model.settings.soulseek.sharedFolder {
                                FolderPath(path: path)
                                Button("Ne plus partager") { model.settings.soulseek.sharedFolder = nil }
                            } else {
                                Text("Aucun").foregroundStyle(.secondary)
                            }
                            Button("Choisir…") {
                                if let path = pick("Quel dossier rendre public sur Soulseek ?") { model.settings.soulseek.sharedFolder = path }
                            }
                        }
                    }
                } header: {
                    Text("Partage supplémentaire")
                } footer: {
                    Text("Facultatif. Les playlists sont partagées tant que la clé est branchée ; celles rangées à la racine de la clé ne le sont pas. Tout le contenu des dossiers choisis devient visible et téléchargeable par n'importe qui sur Soulseek : n'y mets que ce que tu as le droit de diffuser.")
                }
            }
        }
    }
}

private struct QualitySettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("Formats préférés") {
                    FormatPreferenceView(formats: $model.settings.soulseek.preferredFormats)
                }
                Picker("Débit minimum (MP3 et AAC)", selection: $model.settings.soulseek.minBitrate) {
                    ForEach([128, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                }
                Toggle("Éviter les faux « sans perte »", isOn: $model.settings.soulseek.rejectsFakes)
                    .help("Repère les MP3 réenregistrés en FLAC, AIFF ou WAV, et essaie un autre utilisateur")
                Toggle("Bloquer l'utilisateur quand je refuse un faux « sans perte »", isOn: $model.settings.soulseek.blocksFakeSenders)
                    .disabled(!model.settings.soulseek.rejectsFakes)
                    .help("Répondre « Non » dans À vérifier bloque celui qui l'a envoyé")
            } header: {
                Text("Recherche")
            } footer: {
                Text("Le premier format de la liste est choisi en priorité.")
            }
            Section {
                Toggle("Convertir vers le format préféré", isOn: $model.settings.soulseek.convertsFormats)
                Picker("AIFF, WAV et FLAC", selection: $model.settings.soulseek.losslessQuality) {
                    Text("16 bits, 48 kHz maximum").tag(LosslessQuality.compatible)
                    Text("24 bits, 48 kHz maximum").tag(LosslessQuality.high)
                    Text("Qualité d'origine").tag(LosslessQuality.original)
                }
                Picker("MP3 et AAC créés", selection: $model.settings.soulseek.conversionBitrate) {
                    ForEach([192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                }
            } header: {
                Text("Conversion")
            } footer: {
                Text("S'applique aux téléchargements Soulseek et au dossier surveillé. \(advice) FLAC, WAV et AIFF se convertissent entre eux, MP3 et AAC entre eux.\(AudioConverter.mp3Encoder == nil ? " Pour créer des MP3, installe lame : brew install lame." : "")")
            }
        }
    }

    private var advice: String {
        switch model.settings.soulseek.losslessQuality {
        case .compatible: "Lisible sur toutes les platines, environ 10 Mo par minute en AIFF ou WAV."
        case .high: "Environ 16 Mo par minute en AIFF ou WAV."
        case .original: "Jusqu'à 35 Mo par minute, et certaines platines ne lisent pas au-delà de 48 kHz."
        }
    }
}

private struct DownloadSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Stepper(value: $model.settings.soulseek.maxSearches, in: 1...10) {
                    LabeledContent("Recherches en même temps", value: "\(model.settings.soulseek.maxSearches)")
                }
                Stepper(value: $model.settings.soulseek.maxDownloads, in: 1...10) {
                    LabeledContent("Téléchargements en même temps", value: "\(model.settings.soulseek.maxDownloads)")
                }
                Stepper(value: $model.settings.soulseek.cooldown, in: 0...60) {
                    LabeledContent("Pause entre deux lancements", value: "\(model.settings.soulseek.cooldown) s")
                }
            } header: {
                Text("Limites")
            } footer: {
                Text("La pause s'applique aux recherches et aux téléchargements, chacun de son côté.")
            }
            Section {
                Stepper(value: $model.settings.soulseek.queueTimeout, in: 1...60) {
                    LabeledContent("Attente maximum chez un utilisateur", value: "\(model.settings.soulseek.queueTimeout) min")
                }
                Stepper(value: $model.settings.soulseek.maxSources, in: 1...20) {
                    LabeledContent("Utilisateurs essayés par morceau", value: "\(model.settings.soulseek.maxSources)")
                }
                Toggle("Télécharger automatiquement les manquants", isOn: $model.settings.soulseek.autoDownload)
                Toggle("Chercher à nouveau les introuvables chaque jour", isOn: $model.settings.soulseek.retriesDaily)
            } header: {
                Text("Essais")
            } footer: {
                Text("Si un utilisateur refuse ou ne répond pas, le suivant est essayé. Rien n'est cherché quand l'app est fermée.")
            }
            if !model.settings.soulseek.blockedUsers.isEmpty {
                Section("Utilisateurs bloqués") {
                    ForEach(model.settings.soulseek.blockedUsers, id: \.self) { name in
                        LabeledContent(name) {
                            Button("Débloquer") { model.settings.soulseek.blockedUsers.removeAll { $0 == name } }
                        }
                    }
                }
            }
            Section {
                LabeledContent("Dossier") {
                    HStack {
                        FolderPath(path: model.settings.soulseek.cacheFolder)
                        Button("Afficher") {
                            let folder = URL(fileURLWithPath: model.settings.soulseek.cacheFolder)
                            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(folder)
                        }
                        Button("Modifier…") {
                            if let path = pick("Où garder les téléchargements avant leur rangement ?") { model.settings.soulseek.cacheFolder = path }
                        }
                    }
                }
            } header: {
                Text("Cache")
            } footer: {
                Text("Les téléchargements y restent jusqu'à leur rangement sur la clé, puis partent à la corbeille. Changer de dossier relance ce qui est en cours.")
            }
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
