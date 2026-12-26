import AVFoundation

public enum RekordboxError: LocalizedError, Equatable {
    case notExported, unreadable(String), unknownVersion, playlistGone, busy, isRunning, damaged, backupFailed

    public var errorDescription: String? {
        switch self {
        case .notExported: "Aucune bibliothèque rekordbox sur cette clé : exporte d'abord une playlist vers elle depuis rekordbox."
        case .unreadable(let message): "Bibliothèque rekordbox de la clé illisible (\(message))."
        case .unknownVersion: "Le format de la bibliothèque rekordbox de cette clé n'est pas reconnu : rien n'est modifié."
        case .playlistGone: "Cette playlist rekordbox n'existe plus sur la clé."
        case .busy: "La bibliothèque rekordbox de la clé est occupée."
        case .isRunning: "rekordbox est ouvert."
        case .damaged: "La bibliothèque rekordbox de la clé semble abîmée : rien n'est modifié."
        case .backupFailed: "La bibliothèque rekordbox de la clé n'a pas pu être sauvegardée : rien n'est modifié."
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
    /// Depuis la racine de la clé : « /COM/titre.aiff ».
    var path: String
    var isAnalysed: Bool
    var hasArtwork: Bool
    /// Ajouté par CratePrep, et non exporté par rekordbox.
    var isOurs: Bool
    var size: Int
}

struct KeyNewTrack {
    /// Bibliothèque d'origine : la nôtre, pour ne pas désigner par erreur un morceau de celle du Mac.
    static let masterDatabase = 0x4352_5052
    /// Réglage d'affichage, identique pour tous les morceaux exportés par rekordbox.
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

/// Résultat de l'analyse, dont les fichiers sont déjà sur la clé.
struct KeyAnalysis {
    static let none = KeyAnalysis(path: "", tempo: 0, key: nil, date: "")

    var path: String
    /// En centièmes de BPM.
    var tempo: Int
    var key: String?
    var date: String
}

/// Une des deux bibliothèques de la clé. Les identifiants d'un même morceau peuvent différer de l'une à l'autre.
protocol KeyLibrary: AnyObject {
    /// Dans l'ordre d'affichage.
    func nodes() throws -> [KeyNode]
    func tracks() throws -> [KeyTrack]
    func entries(of playlist: Int) throws -> [Int]
    func add(_ track: KeyNewTrack) throws
    func lastArtwork() throws -> Int
    func setArtwork(_ id: Int, path: String, of track: Int) throws
    func setAnalysis(_ analysis: KeyAnalysis, of track: Int) throws
    /// Le fichier a été remplacé, sous le même nom.
    func update(track: Int, size: Int, sound: Sound) throws
    func delete(track: Int) throws
    /// Le morceau est dans une playlist, un historique, ou porte des repères.
    func isUsed(_ track: Int) throws -> Bool
    func edit(_ playlist: Int, removing: Set<Int>, appending: [Int]) throws
}

extension KeyLibrary {
    /// Les playlists ordinaires, désignées par leurs dossiers puis leur nom. Celles que rien ne distingue sont écartées.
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

/// Caractéristiques du son, avec les codes de rekordbox.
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
            // Pour ces formats, Core Audio donne la profondeur sous forme de code.
            bitDepth = [1: 16, 2: 20, 3: 24, 4: 32][format.mFormatFlags] ?? 16
            fileType = format.mFormatID == kAudioFormatFLAC ? 5 : 6
        default:
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let measured = Double(size) * 8 / seconds / 1000
            // La jaquette gonfle la mesure : on retient le débit usuel le plus proche.
            bitRate = [96, 128, 160, 192, 224, 256, 320].min { abs(Double($0) - measured) < abs(Double($1) - measured) } ?? 0
            fileType = format.mFormatID == kAudioFormatMPEGLayer3 ? 1 : 4
        }
    }
}
