import SwiftUI

@main
struct CratePrepApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("CratePrep", id: "main") {
            RootView()
                .environment(model)
                .tint(.crate)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About CratePrep") { AboutPanel.show(history: model.slskdManager.historyURL) }
            }
            // ⌘Z remains that of text fields.
            CommandGroup(after: .undoRedo) {
                Button(model.undoActions.last.map { "Undo: \($0.label)" } ?? "Undo Last Action") { model.undo() }
                    .keyboardShortcut("z", modifiers: [.command, .option])
                    .disabled(model.undoActions.isEmpty)
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .tint(.crate)
        }
    }
}

extension Color {
    static let crate = Color(red: 1, green: 0.36, blue: 0.22)
}
