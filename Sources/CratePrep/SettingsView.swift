import CratePrepCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Files", systemImage: "folder") { FilesSettings() }
            Tab("Quality", systemImage: "waveform") { QualitySettings() }
            Tab("Downloads", systemImage: "arrow.down.circle") { DownloadSettings() }
            Tab("Blocked", systemImage: "person.slash") { BlockedUsersSettings() }
            Tab("Soulseek", systemImage: "person.crop.circle") { AccountSettings() }
            Tab("Deezer", systemImage: "music.quarternote.3") { DeezerSettingsView() }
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
                LabeledContent("Watched folder") {
                    HStack {
                        FolderPath(path: model.settings.inbox)
                        Button("Change…") {
                            if let path = pick(L("Which folder should be watched?")) { model.settings.inbox = path }
                        }
                    }
                }
                Toggle("Move the original to the Trash once filed", isOn: $model.settings.trashOriginals)
                Toggle("Sync playlists on launch", isOn: $model.settings.syncsOnLaunch)
                Toggle("File a track shared by several playlists only once", isOn: $model.settings.avoidsCopies)
            } header: {
                Text("Collection")
            } footer: {
                Text("Files that match a playlist are filed as soon as they arrive in this folder. The others are never touched.")
            }
            Section {
                Toggle("Have rekordbox analyse new tracks", isOn: $model.settings.analysesAutomatically)
            } header: {
                Text("rekordbox")
            } footer: {
                Text("For playlists linked to rekordbox. When the Mac is idle, CratePrep opens rekordbox, has it import the folder, waits for the analysis, then closes it and copies the analysis to the drive. Requires the Accessibility permission.")
            }
            Section {
                ForEach(model.settings.libraryFolders, id: \.self) { path in
                    LabeledContent(short(path)) {
                        Button("Remove", systemImage: "minus.circle") { model.settings.libraryFolders.removeAll { $0 == path } }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                Button("Add a Folder…") {
                    if let path = pick(L("Where should CratePrep look for the tracks you already have?")), !model.settings.libraryFolders.contains(path) {
                        model.settings.libraryFolders.append(path)
                    }
                }
            } header: {
                Text("Tracks already on this Mac")
            } footer: {
                Text("These files are copied to the drive, the originals do not move.")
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
                Toggle("Enable Soulseek", isOn: $model.settings.soulseek.enabled)
                    .onChange(of: model.settings.soulseek.enabled) { _, on in
                        if on { Task { await model.startSlskd() } } else { model.stopSlskd() }
                    }
                if model.settings.soulseek.enabled {
                    LabeledContent("Username") {
                        TextField("Soulseek username", text: $model.settings.soulseek.username)
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                    LabeledContent("Password") {
                        SecureField("Soulseek password", text: $model.settings.soulseek.password)
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                    SlskdStatusRow()
                }
            } header: {
                Text("Account")
            } footer: {
                Text("Downloads missing tracks from the Soulseek network. Create an account on [slsknet.org](https://www.slsknet.org/news/node/1) if you do not have one.")
            }
            if model.settings.soulseek.enabled {
                Section {
                    Toggle("Share a buffer folder", isOn: $model.settings.soulseek.sharesBuffer)
                    if model.settings.soulseek.sharesBuffer {
                        LabeledContent("Buffer folder") {
                            HStack {
                                FolderPath(path: model.settings.soulseek.bufferFolder)
                                Button("Show") { NSWorkspace.shared.open(URL(fileURLWithPath: model.settings.soulseek.bufferFolder)) }
                                Button("Change…") {
                                    if let path = pick(L("Which buffer folder should be public on Soulseek?")) { model.settings.soulseek.bufferFolder = path }
                                }
                            }
                        }
                        Stepper(value: $model.settings.soulseek.bufferCount, in: 5...200, step: 5) {
                            LabeledContent("Minimum number of files", value: "\(model.settings.soulseek.bufferCount)")
                        }
                    }
                } header: {
                    Text("Buffer folder")
                } footer: {
                    Text("Some users send nothing to people who share too few files. CratePrep tops up this folder with metronome clicks; you can add whatever you want to it, all its content is public.")
                }
                Section {
                    Toggle("Share the playlists of the USB drive", isOn: $model.settings.soulseek.sharesPlaylists)
                    if model.settings.soulseek.sharesPlaylists {
                        let names = model.sharedPlaylists.map(\.playlist.name)
                        LabeledContent("Shared right now") {
                            Text(names.isEmpty ? L("No playlists") : names.joined(separator: ", ")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        }
                    }
                    LabeledContent("Personal folder") {
                        HStack {
                            if let path = model.settings.soulseek.sharedFolder {
                                FolderPath(path: path)
                                Button("Stop Sharing") { model.settings.soulseek.sharedFolder = nil }
                            } else {
                                Text("None").foregroundStyle(.secondary)
                            }
                            Button("Choose…") {
                                if let path = pick(L("Which folder should be public on Soulseek?")) { model.settings.soulseek.sharedFolder = path }
                            }
                        }
                    }
                } header: {
                    Text("Additional sharing")
                } footer: {
                    Text("Optional. Playlists are shared as long as the drive is plugged in; those filed at the root of the drive are not. All the content of the chosen folders becomes visible and downloadable by anyone on Soulseek: only put in them what you have the right to distribute.")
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
                LabeledContent("Preferred formats") {
                    FormatPreferenceView(formats: $model.settings.soulseek.preferredFormats)
                }
                Picker("Minimum bitrate (MP3 and AAC)", selection: $model.settings.soulseek.minBitrate) {
                    ForEach([128, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                }
                Toggle("Avoid fake lossless files", isOn: $model.settings.soulseek.rejectsFakes)
                    .help("Spots MP3 files re-recorded as FLAC, AIFF or WAV, and tries another user")
                Toggle("Block the user when I reject a fake lossless file", isOn: $model.settings.soulseek.blocksFakeSenders)
                    .disabled(!model.settings.soulseek.rejectsFakes)
                    .help("Answering “No” in To review blocks whoever sent it")
            } header: {
                Text("Search")
            } footer: {
                Text("The first format in the list has priority.")
            }
            Section {
                Toggle("Convert to the preferred format", isOn: $model.settings.soulseek.convertsFormats)
                Picker("AIFF, WAV and FLAC", selection: $model.settings.soulseek.losslessQuality) {
                    Text("16-bit, 48 kHz maximum").tag(LosslessQuality.compatible)
                    Text("24-bit, 48 kHz maximum").tag(LosslessQuality.high)
                    Text("Original quality").tag(LosslessQuality.original)
                }
                Picker("MP3 and AAC created", selection: $model.settings.soulseek.conversionBitrate) {
                    ForEach([192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                }
            } header: {
                Text("Conversion")
            } footer: {
                Text(L("Applies to Soulseek downloads and to the watched folder. \(advice) FLAC, WAV and AIFF convert between each other, and so do MP3 and AAC.")
                    + (AudioConverter.mp3Encoder == nil ? " " + L("To create MP3 files, install lame: brew install lame.") : ""))
            }
        }
    }

    private var advice: String {
        switch model.settings.soulseek.losslessQuality {
        case .compatible: L("Readable by every player, about 10 MB per minute in AIFF or WAV.")
        case .high: L("About 16 MB per minute in AIFF or WAV.")
        case .original: L("Up to 35 MB per minute, and some players cannot read above 48 kHz.")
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
                    LabeledContent("Searches at the same time", value: "\(model.settings.soulseek.maxSearches)")
                }
                Stepper(value: $model.settings.soulseek.maxDownloads, in: 1...10) {
                    LabeledContent("Downloads at the same time", value: "\(model.settings.soulseek.maxDownloads)")
                }
                Stepper(value: $model.settings.soulseek.cooldown, in: 0...60) {
                    LabeledContent("Pause between two starts", value: "\(model.settings.soulseek.cooldown) s")
                }
            } header: {
                Text("Limits")
            } footer: {
                Text("The pause applies to searches and downloads separately.")
            }
            Section {
                Stepper(value: $model.settings.soulseek.queueTimeout, in: 1...60) {
                    LabeledContent("Maximum wait with a user", value: "\(model.settings.soulseek.queueTimeout) min")
                }
                Stepper(value: $model.settings.soulseek.maxSources, in: 1...20) {
                    LabeledContent("Users tried per track", value: "\(model.settings.soulseek.maxSources)")
                }
                Toggle("Download missing tracks automatically", isOn: $model.settings.soulseek.autoDownload)
                Toggle("Search again every day for tracks not found", isOn: $model.settings.soulseek.retriesDaily)
            } header: {
                Text("Attempts")
            } footer: {
                Text("If a user refuses or does not respond, the next one is tried. Nothing is searched while the app is closed.")
            }
            Section {
                LabeledContent("Folder") {
                    HStack {
                        FolderPath(path: model.settings.soulseek.cacheFolder)
                        Button("Show") {
                            let folder = URL(fileURLWithPath: model.settings.soulseek.cacheFolder)
                            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(folder)
                        }
                        Button("Change…") {
                            if let path = pick(L("Where should downloads be kept before they are filed?")) { model.settings.soulseek.cacheFolder = path }
                        }
                    }
                }
            } header: {
                Text("Cache")
            } footer: {
                Text("Downloads stay there until they are filed on the drive, then go to the Trash. Changing the folder restarts what is in progress.")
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
                Text("Stopped").foregroundStyle(.secondary)
                Button("Start") { Task { await model.startSlskd() } }
            case .notInstalled:
                Image(systemName: "arrow.down.circle").foregroundStyle(.orange)
                Text("Engine not installed").foregroundStyle(.secondary)
                Button("Install") { Task { await model.installSlskd() } }
                    .disabled(model.slskdInstalling)
            case .installing(let message):
                ProgressView().controlSize(.small)
                Text(message.isEmpty ? L("Installing…") : message).foregroundStyle(.secondary)
            case .starting:
                ProgressView().controlSize(.small)
                Text("Starting…").foregroundStyle(.secondary)
            case .running:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Connected").foregroundStyle(.secondary)
                Button("Restart") { Task { await model.restartSlskd() } }
            case .error(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(message).foregroundStyle(.red).lineLimit(4).textSelection(.enabled)
                Button("Try Again") { Task { await model.startSlskd() } }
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
                    Button("Move Up", systemImage: "chevron.up") { move(format, by: -1) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(formats.first == format)
                    Button("Move Down", systemImage: "chevron.down") { move(format, by: 1) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(formats.last == format)
                    Button("Remove", systemImage: "minus.circle") { formats.removeAll { $0 == format } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            let available = AudioPreference.allCases.filter { !formats.contains($0) }
            if !available.isEmpty {
                Menu("Add…") {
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

private struct BlockedUsersSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            if model.settings.soulseek.blockedUsers.isEmpty {
                ContentUnavailableView("No blocked users", systemImage: "person.slash",
                                       description: Text("Users you block from Soulseek results appear here."))
            } else {
                Section("Blocked users") {
                    ForEach(model.settings.soulseek.blockedUsers, id: \.self) { name in
                        LabeledContent(name) {
                            Button("Unblock") { model.settings.soulseek.blockedUsers.removeAll { $0 == name } }
                        }
                    }
                }
            }
        }
    }
}

private struct DeezerSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Enable Deezer", isOn: $model.settings.deezer.enabled)
                if model.settings.deezer.enabled {
                    Picker("Quality", selection: $model.settings.deezer.quality) {
                        ForEach(DeezerQuality.allCases) { Text($0.label).tag($0) }
                    }
                    Stepper(value: $model.settings.deezer.maxDownloads, in: 1...5) {
                        LabeledContent("Downloads at the same time", value: "\(model.settings.deezer.maxDownloads)")
                    }
                }
            } header: {
                Text("Deezer")
            } footer: {
                Text("Downloads tracks from Deezer, available as a fallback in the manual search window.")
            }
        }
    }
}
