import AppKit
import ApplicationServices
import CratePrepCore

/// Fait importer un dossier par rekordbox, comme on le ferait à la main : rekordbox analyse ensuite tout seul les nouveaux morceaux.
/// Il ne propose rien d'autre pour cela, et sa base n'est jamais modifiée par l'app.
@MainActor
enum RekordboxImporter {
    enum Failure: LocalizedError {
        case notInstalled, notAllowed, notReady, menuNotFound, panelNotFound, wrongFolder, interrupted

        var errorDescription: String? {
            switch self {
            case .notInstalled: "rekordbox n'est pas installé."
            case .notAllowed: "Autorise CratePrep dans Réglages Système › Confidentialité et sécurité › Accessibilité, puis réessaie."
            case .notReady: "rekordbox ne répond pas. Ferme ses fenêtres de dialogue, puis réessaie."
            case .menuNotFound: "Le menu d'import de rekordbox est introuvable."
            case .panelNotFound: "La fenêtre d'import de rekordbox ne s'est pas ouverte."
            case .wrongFolder: "Le dossier n'a pas pu être choisi dans rekordbox. Rien n'a été importé."
            case .interrupted: "Une autre app est passée devant rekordbox. Rien n'a été importé."
            }
        }
    }

    static let bundleID = "com.pioneerdj.rekordboxdj"

    static var running: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated } }

    static var isAllowed: Bool { AXIsProcessTrusted() }

    /// Affiche la demande de macOS si l'autorisation manque.
    @discardableResult static func askPermission() -> Bool { AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }

    /// Renvoie `true` si rekordbox a été ouvert pour l'occasion.
    static func open() async throws -> Bool {
        if running != nil { return false }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { throw Failure.notInstalled }
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    /// Pendant son démarrage, rekordbox ignore la demande : elle est répétée.
    static func quit() async {
        for _ in 0..<10 {
            guard let app = running else { return }
            app.terminate()
            try? await Task.sleep(for: .seconds(3))
        }
    }

    static func importFolder(_ folder: URL) async throws {
        guard isAllowed else { throw Failure.notAllowed }
        guard let app = running else { throw Failure.notReady }
        let root = Element(AXUIElementCreateApplication(app.processIdentifier))
        AXUIElementSetMessagingTimeout(root.raw, 3)
        guard let item = await wait(seconds: 60, { importItem(root) }) else { throw running == nil ? Failure.notReady : Failure.menuNotFound }
        guard openPanel(root) == nil else { throw Failure.notReady }

        // Le menu existe avant que rekordbox soit prêt.
        guard await wait(seconds: 60, { root.children(kAXWindowsAttribute).isEmpty ? nil : true }) != nil else { throw Failure.notReady }
        try await Task.sleep(for: .seconds(2))
        // La fenêtre d'import peut bloquer la réponse : seule son apparition compte. Au démarrage, un premier essai peut être ignoré.
        var opened: Element?
        for _ in 0..<8 where opened == nil {
            (importItem(root) ?? item).press()
            opened = await wait(seconds: 6) { openPanel(root) }
        }
        guard let panel = opened else { throw Failure.panelNotFound }
        // Un essai répété peut ouvrir une deuxième fenêtre après la première.
        defer { Task { if let extra = await wait(seconds: 3, { openPanel(root) }) { extra.button("CancelButton")?.press() } } }
        do { try await choose(folder, in: panel, of: root, app) } catch {
            panel.button("CancelButton")?.press()
            throw error
        }
    }

    /// Menu Fichier › Importer › Importer un dossier, reconnu à sa place : les titres changent avec la langue.
    private static func importItem(_ root: Element) -> Element? {
        guard let bar = root.element(kAXMenuBarAttribute), case let menus = bar.children, menus.count > 3,
              let first = menus[2].children.first?.children.first, case let items = first.children.first?.children ?? [], items.count == 3,
              items[1].string(kAXTitleAttribute)?.isEmpty == false, items[1].isEnabled else { return nil }
        return items[1]
    }

    private static func openPanel(_ root: Element) -> Element? {
        for window in root.children(kAXWindowsAttribute) {
            for candidate in [window] + window.children where candidate.button("OKButton") != nil && candidate.button("CancelButton") != nil { return candidate }
        }
        return nil
    }

    private static func choose(_ folder: URL, in panel: Element, of root: Element, _ app: NSRunningApplication) async throws {
        app.activate()
        guard await wait(seconds: 5, { app.isActive ? true : nil }) != nil else { throw Failure.interrupted }
        // ⇧⌘G : « Aller au dossier ».
        try press(5, [.maskCommand, .maskShift], app)
        guard let field = await wait(seconds: 5, { panel.first(depth: 6) { $0.string(kAXIdentifierAttribute) == "PathTextField" } }) else { throw Failure.wrongFolder }
        AXUIElementSetAttributeValue(field.raw, kAXValueAttribute as CFString, (folder.path + "/") as CFString)
        try await Task.sleep(for: .milliseconds(700))
        guard field.string(kAXValueAttribute)?.hasPrefix(folder.path) == true else { throw Failure.wrongFolder }
        try press(36, [], app)
        // Le dossier affiché doit être le bon : sinon rekordbox importerait un autre dossier.
        let name = folder.lastPathComponent.precomposedStringWithCanonicalMapping
        guard let button = await wait(seconds: 5, { () -> Element? in
            let isGone = panel.first(depth: 6) { $0.string(kAXIdentifierAttribute) == "PathTextField" } == nil
            let shown = panel.first(depth: 6) {
                $0.string(kAXRoleAttribute) == kAXPopUpButtonRole && $0.string(kAXValueAttribute)?.precomposedStringWithCanonicalMapping == name
            }
            guard isGone, shown != nil, let button = panel.button("OKButton"), button.isEnabled else { return nil }
            return button
        }) else { throw Failure.wrongFolder }
        button.press()
        guard await wait(seconds: 10, { openPanel(root) == nil ? true : nil }) != nil else { throw Failure.wrongFolder }
    }

    /// Les touches vont à l'app de devant : on s'assure juste avant que c'est bien rekordbox.
    private static func press(_ key: CGKeyCode, _ flags: CGEventFlags, _ app: NSRunningApplication) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { throw Failure.interrupted }
        let source = CGEventSource(stateID: .privateState)
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    private static func wait<T>(seconds: Double, _ value: () -> T?) async -> T? {
        let end = Date().addingTimeInterval(seconds)
        while true {
            if let found = value() { return found }
            guard Date() < end, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    /// Un élément de l'interface de rekordbox.
    private struct Element {
        let raw: AXUIElement
        init(_ raw: AXUIElement) { self.raw = raw }

        private func value(_ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(raw, name as CFString, &result) == .success ? result : nil
        }

        func string(_ name: String) -> String? { value(name) as? String }
        func children(_ name: String) -> [Element] { ((value(name) as? [AXUIElement]) ?? []).map(Element.init) }
        var children: [Element] { children(kAXChildrenAttribute) }
        var isEnabled: Bool { value(kAXEnabledAttribute) as? Bool ?? false }

        func element(_ name: String) -> Element? {
            guard let found = value(name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
            return Element(found as! AXUIElement)
        }

        func button(_ identifier: String) -> Element? {
            first(depth: 3) { $0.string(kAXRoleAttribute) == kAXButtonRole && $0.string(kAXIdentifierAttribute) == identifier }
        }

        /// Les listes de fichiers peuvent être immenses : elles ne sont pas parcourues.
        func first(depth: Int, _ matches: (Element) -> Bool) -> Element? {
            if matches(self) { return self }
            guard depth > 0, !["AXBrowser", kAXOutlineRole, kAXTableRole, kAXListRole].contains(string(kAXRoleAttribute) ?? "") else { return nil }
            for child in children { if let found = child.first(depth: depth - 1, matches) { return found } }
            return nil
        }

        func press() { AXUIElementPerformAction(raw, kAXPressAction as CFString) }
    }
}
