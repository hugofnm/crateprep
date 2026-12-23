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
