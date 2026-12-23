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
