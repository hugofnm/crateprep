import AVFoundation

public enum RekordboxError: LocalizedError, Equatable {
    case notExported, unreadable(String), unknownVersion, playlistGone, busy, isRunning, damaged, backupFailed

    public var errorDescription: String? {
        switch self {
        case .notExported: L("No rekordbox library on this drive: first export a playlist to it from rekordbox.")
        case .unreadable(let message): L("The rekordbox library of the drive cannot be read (\(message)).")
        case .unknownVersion: L("The format of the rekordbox library on this drive is not recognized: nothing is modified.")
        case .playlistGone: L("This rekordbox playlist no longer exists on the drive.")
        case .busy: L("The rekordbox library of the drive is busy.")
        case .isRunning: L("rekordbox is open.")
        case .damaged: L("The rekordbox library of the drive seems damaged: nothing is modified.")
        case .backupFailed: L("The rekordbox library of the drive could not be backed up: nothing is modified.")
        }
    }
}

struct KeyNode {
    enum Kind { case playlist, folder, other }

    var id: Int
    var parent: Int
    var name: String
    var kind: Kind
}

struct KeyTrack {
    var id: Int
    /// From the root of the drive: "/COM/title.aiff".
    var path: String
    var isAnalysed: Bool
    var hasArtwork: Bool
    /// Added by CratePrep, not exported by rekordbox.
    var isOurs: Bool
    var size: Int
}

struct KeyNewTrack {
    /// Library of origin: ours, so as not to point by mistake to a track of the Mac's library.
    static let masterDatabase = 0x4352_5052
    /// Display setting, identical for every track exported by rekordbox.
    static let contentLink = 0xC0700

    var id: Int
    var masterID: Int
    var path: String
    var size: Int
    var sound: Sound
    var title: String
    var artist: String?
    var albumArtist: String?
    var composer: String?
    var album: String?
    var genre: String?
    var isrc: String
    var trackNumber: Int
    var discNumber: Int
    var year: Int
    var dateCreated: String
    var dateAdded: String

    var fileName: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// Result of the analysis, whose files are already on the drive.
struct KeyAnalysis {
    static let none = KeyAnalysis(path: "", tempo: 0, key: nil, date: "")

    var path: String
    /// In hundredths of BPM.
    var tempo: Int
    var key: String?
    var date: String
}

/// One of the two libraries of the drive. The identifiers of the same track can differ from one to the other.
protocol KeyLibrary: AnyObject {
    /// In display order.
    func nodes() throws -> [KeyNode]
    func tracks() throws -> [KeyTrack]
    func entries(of playlist: Int) throws -> [Int]
    func add(_ track: KeyNewTrack) throws
    func lastArtwork() throws -> Int
    func setArtwork(_ id: Int, path: String, of track: Int) throws
    func setAnalysis(_ analysis: KeyAnalysis, of track: Int) throws
    /// The file was replaced, under the same name.
    func update(track: Int, size: Int, sound: Sound) throws
    func delete(track: Int) throws
    /// The track is in a playlist, a history, or carries cue points.
    func isUsed(_ track: Int) throws -> Bool
    func edit(_ playlist: Int, removing: Set<Int>, appending: [Int]) throws
}

extension KeyLibrary {
    /// Ordinary playlists, identified by their folders then their name. Those that nothing tells apart are left out.
    func playlists() throws -> [(path: [String], id: Int)] {
        let children = Dictionary(grouping: try nodes(), by: \.parent)
        var result: [(path: [String], id: Int)] = [], seen: Set<Int> = []
        func visit(_ parent: Int, _ folders: [String]) {
            for node in children[parent] ?? [] where seen.insert(node.id).inserted {
                switch node.kind {
                case .folder: visit(node.id, folders + [node.name])
                case .playlist: result.append((folders + [node.name], node.id))
                case .other: break
                }
            }
        }
        visit(0, [])
        let counts = Dictionary(result.map { ($0.path, 1) }, uniquingKeysWith: +)
        return result.filter { counts[$0.path] == 1 }
    }
}

/// Characteristics of the sound, with rekordbox codes.
struct Sound: Hashable, Sendable {
    var length = 0, sampleRate = 0, bitDepth = 16, bitRate = 0, fileType = 0

    init?(_ url: URL) {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        let format = file.fileFormat.streamDescription.pointee
        sampleRate = Int(format.mSampleRate)
        guard sampleRate > 0 else { return nil }
        let seconds = Double(file.length) / format.mSampleRate
        length = Int(seconds)
        switch format.mFormatID {
        case kAudioFormatLinearPCM:
            bitDepth = Int(format.mBitsPerChannel)
            bitRate = sampleRate * bitDepth * Int(format.mChannelsPerFrame) / 1000
            fileType = url.pathExtension.lowercased() == "wav" ? 11 : 12
        case kAudioFormatFLAC, kAudioFormatAppleLossless:
            // For these formats, Core Audio gives the depth as a code.
            bitDepth = [1: 16, 2: 20, 3: 24, 4: 32][format.mFormatFlags] ?? 16
            fileType = format.mFormatID == kAudioFormatFLAC ? 5 : 6
        default:
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let measured = Double(size) * 8 / seconds / 1000
            // The cover inflates the measurement: keep the closest usual bitrate.
            bitRate = [96, 128, 160, 192, 224, 256, 320].min { abs(Double($0) - measured) < abs(Double($1) - measured) } ?? 0
            fileType = format.mFormatID == kAudioFormatMPEGLayer3 ? 1 : 4
        }
    }
}
