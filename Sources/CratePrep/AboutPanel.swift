import AppKit
import CratePrepCore

/// The macOS "About" window, completed with the Soulseek exchanges.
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
        guard let totals else { return L("Soulseek statistics unreadable") }
        let size = ByteCountFormatStyle(style: .file, allowedUnits: [.mb, .gb, .tb], spellsOutZero: false)
        return [
            L("Downloaded: \(totals.downloaded.formatted(size))"),
            L("Uploaded: \(totals.uploaded.formatted(size))"),
            L("Ratio: \(totals.ratio?.formatted(.number.precision(.fractionLength(2))) ?? "–")"),
        ].joined(separator: "\n")
    }
}
