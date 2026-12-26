import AppKit
import CratePrepCore

/// Fenêtre « À propos » de macOS, complétée par les échanges Soulseek.
@MainActor enum AboutPanel {
    static func show(history: URL) {
        Task {
            let totals = await Task.detached { try? TransferTotals(slskdHistory: history) }.value
            NSApp.orderFrontStandardAboutPanel(options: [.credits: credits(totals)])
            NSApp.activate()
        }
    }

    private static func credits(_ totals: TransferTotals?) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineSpacing = 2
        return NSAttributedString(string: text(totals), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ])
    }

    private static func text(_ totals: TransferTotals?) -> String {
        guard let totals else { return "Statistiques Soulseek illisibles" }
        let size = ByteCountFormatStyle(style: .file, allowedUnits: [.mb, .gb, .tb], spellsOutZero: false)
        return """
        Téléchargé : \(totals.downloaded.formatted(size))
        Envoyé : \(totals.uploaded.formatted(size))
        Ratio : \(totals.ratio?.formatted(.number.precision(.fractionLength(2))) ?? "–")
        """
    }
}
