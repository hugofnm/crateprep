import CratePrepCore
import SwiftUI

extension DownloadItem {
    var failure: String? { if case .failed(let message) = phase { message } else { nil } }

    var shortStatus: String {
        switch phase {
        case .queued: L("Waiting")
        case .searching: L("Searching…")
        case .found: L("Found, waiting its turn")
        case .waiting: transfer?.placeInQueue.map { L("In queue, no. \($0)") } ?? L("In queue")
        case .downloading: L("Downloading")
        case .done: L("Finished")
        case .failed(let message): message
        }
    }
}

/// Progress of Soulseek downloads and log.
struct DownloadsView: View {
    static let selectionID = "downloads"

    private enum Tab { case downloads, log }

    @Environment(AppModel.self) private var model
    @State private var tab = Tab.downloads

    var body: some View {
        VStack(spacing: 0) {
            Picker("View", selection: $tab) {
                Text("Downloads").tag(Tab.downloads)
                Text("Log").tag(Tab.log)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320).padding(12)
            Divider()
            switch tab {
            case .downloads: list
            case .log: LogView()
            }
        }
        .navigationTitle("Downloads")
        .navigationSubtitle(subtitle)
        .toolbar {
            Button("Clear Finished", systemImage: "checkmark.circle") { model.downloads.clearFinished() }
                .help("Removes finished or failed downloads from the list")
                .disabled(!model.downloads.items.contains(where: \.isFinished))
            Button("Cancel All", systemImage: "xmark.circle") { model.cancelAllDownloads() }
                .help("Cancels everything in progress or waiting")
                .disabled(model.downloads.activeCount == 0)
        }
    }

    private var subtitle: String {
        switch model.slskdStatus {
        case .running:
            if !model.downloads.isOnline, model.downloads.activeCount > 0 { return L("Soulseek server disconnected, reconnecting…") }
            let count = model.downloads.items.filter { $0.phase == .downloading }.count
            return count > 0 ? L("\(count) in progress · \(Self.speed(model.downloads.totalSpeed))") : L("Connected")
        case .starting, .installing: return L("Connecting to Soulseek…")
        case .error: return L("Soulseek error, see the log")
        case .stopped, .notInstalled: return L("Soulseek stopped, see the settings")
        }
    }

    private var list: some View {
        List {
            section(L("In progress")) { $0.isTransferring || $0.phase == .searching }
            section(L("Waiting")) { $0.phase == .queued || $0.phase == .found }
            section(L("Failed")) { $0.failure != nil }
            section(L("Done")) { $0.phase == .done }
        }
        .listStyle(.inset)
        .overlay {
            if model.downloads.items.isEmpty {
                ContentUnavailableView("No downloads", systemImage: "arrow.down.circle",
                                       description: Text("Tick some missing tracks in a playlist, then start downloading them."))
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ matches: (DownloadItem) -> Bool) -> some View {
        let items = model.downloads.items.filter(matches)
        if !items.isEmpty {
            Section("\(title) (\(items.count))") { ForEach(items) { DownloadRow(item: $0) } }
        }
    }

    static func speed(_ bytes: Double) -> String { "\(Int64(bytes).formatted(.byteCount(style: .file)))/s" }
}

private struct DownloadRow: View {
    @Environment(AppModel.self) private var model
    var item: DownloadItem

    var body: some View {
        HStack(spacing: 12) {
            Artwork(track: item.track, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.track.title).lineLimit(1)
                    Text(item.track.artist).foregroundStyle(.secondary).lineLimit(1)
                }
                if item.isTransferring { ProgressView(value: item.fraction).accessibilityLabel("Progress") }
                if item.phase == .searching { ProgressView().progressViewStyle(.linear) }
                Text(detail).font(.caption).monospacedDigit().lineLimit(2)
                    .foregroundStyle(item.failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .help(item.current?.file.filename ?? "")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.failure != nil {
                if let search = model.search(for: item) {
                    Button("Manual search", systemImage: "magnifyingglass") { model.manualSearch = search }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Choose a file yourself")
                }
                Button("Try Again", systemImage: "arrow.clockwise") { model.downloads.retry(item.id) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Try Again")
            }
            Button(item.isFinished ? "Remove" : "Cancel", systemImage: "xmark.circle") { model.cancelDownload(item.id) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                .help(item.isFinished ? "Remove from the list" : "Cancel")
        }
        .padding(.vertical, 4)
        .contextMenu {
            if let username = item.current?.username {
                Button("Block \(username)") { model.block(username) }.disabled(model.settings.soulseek.blockedUsers.contains(username))
            }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if item.phase == .downloading {
            let style = ByteCountFormatStyle(style: .file)
            parts.append(L("\(item.bytes.formatted(style)) of \(item.size.formatted(style))"))
            parts.append(DownloadsView.speed(item.speed))
            if item.speed > 0 {
                let left = Double(item.size - item.bytes) / item.speed
                parts.append(L("\(Duration.seconds(left).formatted(.time(pattern: .minuteSecond))) left"))
            }
        } else {
            parts.append(item.shortStatus)
        }
        if item.isDeezer {
            parts.append("Deezer")
        } else if !item.isFinished, let source = item.current {
            let format = source.file.fileExtension.uppercased()
            if item.isExtendedSource { parts.append(L("Extended version")) }
            parts.append(source.conversion.map { L("\(format) to convert to \($0.label), from \(source.username)") } ?? L("\(format) from \(source.username)"))
            if item.source > 0 { parts.append(L("source \(item.source + 1) of \(item.sources.count)")) }
        }
        return parts.joined(separator: " · ")
    }
}

private struct LogView: View {
    @Environment(AppModel.self) private var model
    @State private var problemsOnly = false

    var body: some View {
        let lines = model.log.lines.reversed().filter { !problemsOnly || $0.level != .info }
        VStack(spacing: 0) {
            HStack {
                Toggle("Problems only", isOn: $problemsOnly).toggleStyle(.checkbox)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.reversed().map(\.formatted).joined(separator: "\n"), forType: .string)
                }
                .disabled(lines.isEmpty)
                Menu("Files") {
                    Button("CratePrep log") { NSWorkspace.shared.activateFileViewerSelecting([model.log.fileURL]) }
                    Button("slskd log") { NSWorkspace.shared.activateFileViewerSelecting([model.slskdManager.logURL]) }
                }
                .fixedSize()
                Button("Clear") { model.log.clear() }.disabled(model.log.lines.isEmpty)
            }
            .controlSize(.small).padding(.horizontal, 16).padding(.vertical, 8)
            List(Array(lines)) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(line.date, format: .dateTime.hour().minute().second()).foregroundStyle(.tertiary)
                    Text(line.text).foregroundStyle(color(line.level)).textSelection(.enabled)
                }
                .font(.callout.monospacedDigit())
                .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .overlay { if lines.isEmpty { ContentUnavailableView("Log empty", systemImage: "doc.text") } }
        }
    }

    private func color(_ level: ActivityLog.Level) -> Color {
        switch level {
        case .info: .primary
        case .warning: .orange
        case .error: .red
        }
    }
}
