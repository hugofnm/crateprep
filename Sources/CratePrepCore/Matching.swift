import Foundation

public struct AudioCandidate: Sendable, Hashable {
    public var path: String
    public var origin: FileOrigin
    public var title: String?
    public var artist: String?
    public var duration: Double?

    public init(path: String, origin: FileOrigin, title: String? = nil, artist: String? = nil, duration: Double? = nil) {
        self.path = path
        self.origin = origin
        self.title = title
        self.artist = artist
        self.duration = duration
    }
}

public enum MatchVerdict: Equatable, Sendable {
    case certain
    case review(String)
}

public struct Match: Sendable {
    public var entryKey: String
    public var candidate: AudioCandidate
    public var verdict: MatchVerdict
    public var score: Double
}

public enum TextNormalizer {
    public static func normalize(_ text: String) -> String {
        var result = text.applyingTransform(.toLatin, reverse: false) ?? text
        result = result.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
        result = result.replacingOccurrences(of: "[’'`´]", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "&", with: " and ")
        result = result.replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespaces)
    }

    static func tokens(_ text: String) -> [String] { normalize(text).split(separator: " ").map(String.init) }

    /// Levenshtein similarity, from 0 to 1.
    static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        if x.isEmpty || y.isEmpty { return 0 }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...y.count {
                let above = row[j]
                row[j] = x[i - 1] == y[j - 1] ? diagonal : min(diagonal, above, row[j - 1]) + 1
                diagonal = above
            }
        }
        return 1 - Double(row[y.count]) / Double(max(x.count, y.count))
    }
}

/// Vocabulary of the mentions that surround a title.
enum TitleWords {
    /// Mentions that refer to a recording other than the original.
    static let versions: Set<String> = [
        "remix", "live", "acoustic", "instrumental", "karaoke", "extended", "club", "dub", "bootleg", "rework", "vip",
        "slowed", "sped", "nightcore", "cover", "mashup", "acapella", "demo", "tribute", "flip", "refix", "8d",
        "boosted", "reprise", "reverb", "reverbed",
    ]
    /// Mentions preceded by a name: "(Tiësto Remix)", "(Kygo Edit)".
    static let credited: Set<String> = ["remix", "bootleg", "rework", "flip", "refix", "edit", "mix"]
    /// Mentions that do not affect the recording.
    static let neutral: Set<String> = [
        "the", "and", "a", "of", "from", "in", "radio", "edit", "mix", "version", "original", "official", "officiel", "video", "audio",
        "music", "lyrics", "lyric", "clip", "hd", "hq", "4k", "visualizer", "remaster", "remastered", "single", "album",
        "explicit", "clean", "mono", "stereo", "main", "feat", "ft", "featuring", "with", "bonus", "track", "short",
    ]

    static func words(_ text: String) -> [String] {
        TextNormalizer.tokens(text).map { $0 == "rmx" ? "remix" : $0 == "instru" ? "instrumental" : $0 }
    }

    /// Numbers that tell two tracks apart ("Pt. 1", "No. 3"), excluding years and bitrates.
    static func numbers(_ words: [String]) -> Set<String> {
        let roman = ["i": "1", "ii": "2", "iii": "3", "iv": "4", "v": "5", "vi": "6", "vii": "7", "viii": "8", "ix": "9", "x": "10"]
        var result: Set<String> = []
        for (index, word) in words.enumerated() {
            if let value = Int(word) {
                if !(1900...2099).contains(value), ![128, 192, 256, 320].contains(value) { result.insert(String(value)) }
            } else if index > 0, ["pt", "part", "no", "vol", "volume", "chapter"].contains(words[index - 1]), let value = roman[word] {
                result.insert(value)
            }
        }
        return result
    }
}

/// A title and its possible spellings, with or without its parentheses.
struct ParsedTitle {
    struct Form {
        var compact: String
        var tokens: Set<String>

        init(_ normalized: String) {
            compact = normalized.filter { $0 != " " }
            tokens = Set(normalized.split(separator: " ").map(String.init))
        }
    }

    var forms: [Form]
    var versions: Set<String> = []
    var numbers: Set<String>

    private static let bracket = try! NSRegularExpression(pattern: "[(\\[]([^()\\[\\]]*)[)\\]]")
    private static let featuring = try! NSRegularExpression(pattern: "\\s(feat|ft|featuring)\\b.*", options: .caseInsensitive)
    // "Title - Radio Edit": the end is a mention only if it uses that vocabulary.
    private static let suffix = try! NSRegularExpression(
        pattern: "\\s-\\s[^-]*\\b(edit|mix|version|remaster|remastered|\(TitleWords.versions.sorted().joined(separator: "|")))\\b[^-]*$",
        options: .caseInsensitive)

    init(_ raw: String) {
        var text = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "–", with: "-")
        var asides: [String] = []
        var inline = text
        func remove(_ pattern: NSRegularExpression) -> String? {
            guard let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range, in: text) else { return nil }
            let removed = String(text[range])
            text.replaceSubrange(range, with: " ")
            return removed
        }
        while let aside = remove(Self.bracket) {
            asides.append(aside)
            // An ordinary parenthesis is part of the title: "Sweet Dreams (Are Made of This)".
            let words = TitleWords.words(aside)
            let isNote = words.first.map { ["feat", "ft", "featuring", "with"].contains($0) } ?? true
            if isNote || !TitleWords.versions.isDisjoint(with: words) || !TitleWords.credited.isDisjoint(with: words)
                || words.allSatisfy({ TitleWords.neutral.contains($0) || Int($0) != nil }) {
                inline = inline.replacingOccurrences(of: aside, with: " ")
            }
        }
        _ = remove(Self.featuring)
        if let aside = remove(Self.suffix) { asides.append(aside) }

        var plain = TextNormalizer.normalize(text)
        if plain.isEmpty { plain = TextNormalizer.normalize(raw) }
        let whole = TextNormalizer.normalize(inline)
        forms = [Form(plain)]
        if whole != plain, !whole.isEmpty { forms.append(Form(whole)) }

        for aside in asides {
            let words = TitleWords.words(aside)
            versions.formUnion(TitleWords.versions.intersection(words))
            // The name of the remixer tells apart two remixes of the same title.
            if !TitleWords.credited.isDisjoint(with: words) {
                versions.formUnion(words.filter { !TitleWords.neutral.contains($0) && Int($0) == nil })
            }
        }
        numbers = TitleWords.numbers(TitleWords.words(raw))
    }

    /// Best resemblance between the spellings of two titles.
    func similarity(to other: ParsedTitle) -> Double {
        var best = 0.0
        for a in forms {
            for b in other.forms {
                // Quick filter: without a common word, only a joined spelling ("Hey Ya" / "HeyYa") can still match.
                let shared = a.tokens.intersection(b.tokens).count
                guard shared > 0 || abs(a.compact.count - b.compact.count) <= 2 else { continue }
                let dice = 2 * Double(shared) / Double(a.tokens.count + b.tokens.count)
                best = max(best, dice)
                let longest = Double(max(a.compact.count, b.compact.count))
                // No need to compute the distance if the length is enough to rule it out.
                if best < 1, 1 - Double(abs(a.compact.count - b.compact.count)) / longest >= 0.75 {
                    best = max(best, TextNormalizer.similarity(a.compact, b.compact))
                }
            }
        }
        return best
    }
}

public struct TrackMatcher: Sendable {
    public init() {}

    private struct Reading {
        var title: ParsedTitle
        var artist: String?
    }

    private struct File {
        var candidate: AudioCandidate
        var readings: [Reading]
        /// Every word of the name and the title: a "Karaoke" mention counts wherever it is.
        var words: Set<String>
        var versions: Set<String>
    }

    fileprivate struct Target {
        var key: String
        var track: Track
        var rejected: Set<String>
        var title: ParsedTitle
        var artists: [String]
        var fullArtist: String
        var words: Set<String>
    }

    /// Assigns each file to one track at most, starting with the surest pairs.
    public func match(_ entries: [(key: String, entry: TrackEntry)], with candidates: [AudioCandidate]) -> [Match] {
        let targets = entries.map { Self.target(key: $0.key, $0.entry) }
        var pairs: [Match] = []
        for candidate in candidates {
            let file = Self.file(candidate)
            for target in targets where !target.rejected.contains(candidate.path) {
                if let match = Self.evaluate(target, file) { pairs.append(match) }
            }
        }
        pairs.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.entryKey, $0.candidate.path) < ($1.entryKey, $1.candidate.path)
        }
        var usedEntries: Set<String> = [], usedInbox: Set<String> = []
        return pairs.filter { pair in
            guard !usedEntries.contains(pair.entryKey), !usedInbox.contains(pair.candidate.path) else { return false }
            usedEntries.insert(pair.entryKey)
            // A library file is copied: it can serve several playlists.
            if pair.candidate.origin == .inbox { usedInbox.insert(pair.candidate.path) }
            return true
        }
    }

    /// Compares a single track with many files; `nil` when the title or the artist does not match.
    func verdicts(for track: Track, _ candidates: [AudioCandidate]) -> [MatchVerdict?] {
        let target = Self.target(key: "", TrackEntry(id: "", track: track))
        return candidates.map { Self.evaluate(target, Self.file($0))?.verdict }
    }

    enum NameProblem { case title, version }

    /// Reads a file name more leniently than `match`: the words of the title are enough, in any order.
    /// Another version, however, is always reported.
    func problems(for track: Track, names: [String], extended: Bool = false) -> [NameProblem?] {
        let title = ParsedTitle(track.title), words = Set(TitleWords.words("\(track.title) \(track.artist)"))
        // "Ni**as" is spelled in many ways.
        let clear = track.title.split(separator: " ").filter { !$0.contains("*") }.joined(separator: " ")
        let plain = ParsedTitle(clear).forms[0].tokens, telling = plain.subtracting(TitleWords.neutral)
        let wanted = telling.isEmpty ? plain : telling
        return names.map { name in
            let stem = (name as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ")
            let found = Set(TitleWords.words(stem)), glued = found.joined(separator: " ")
            let versions = TitleWords.versions.intersection(found).union(ParsedTitle(stem).versions)
            if extended {
                guard found.contains("extended"), versions.subtracting(["extended", "club"]).isSubset(of: words) else { return .version }
                if !title.versions.isSubset(of: found) { return .version }
            } else if !versions.isSubset(of: words) || !title.versions.isSubset(of: found) { return .version }
            let present = wanted.filter { found.contains($0) || ($0.count > 3 && glued.contains($0)) }.count
            if Double(present) >= Double(wanted.count) * 0.75 { return nil }
            // Joined or misspelled title.
            let compact = TextNormalizer.normalize(stem).filter { $0 != " " }
            return title.forms.contains { $0.compact.count > 3 && compact.contains($0.compact) } ? nil : .title
        }
    }

    private static func target(key: String, _ entry: TrackEntry) -> Target {
        Target(key: key, track: entry.track, rejected: entry.rejected, title: ParsedTitle(entry.track.title),
               artists: artists(entry.track.artist), fullArtist: artistKey(entry.track.artist),
               words: Set(TitleWords.words("\(entry.track.title) \(entry.track.artist)")))
    }

    private static func evaluate(_ target: Target, _ file: File) -> Match? {
        let candidate = file.candidate
        var best: (score: Double, title: Double, artist: Double, numbers: Set<String>)?
        for reading in file.readings {
            let title = target.title.similarity(to: reading.title)
            guard title >= 0.75 else { continue }
            let artist = artistScore(target, reading.artist)
            guard artist >= 0.5 else { continue }
            let score = title * 0.6 + artist * 0.4
            if best == nil || score > best!.score { best = (score, title, artist, reading.title.numbers) }
        }
        guard var best else { return nil }

        var reason: String?
        if best.artist < 0.85 { reason = L("Artist to confirm") }
        if best.title < 0.88 { reason = L("Similar title") }
        if best.numbers != target.title.numbers {
            reason = L("Number or part to confirm")
            best.score -= 0.15
        }
        if !target.title.versions.isSubset(of: file.words) || !file.versions.isSubset(of: target.words) {
            reason = L("Possibly a different version")
            best.score -= 0.15
        }
        if let wanted = target.track.duration {
            if let actual = candidate.duration, actual > 0 {
                let gap = abs(actual - wanted)
                if gap > 5 {
                    reason = L("Different duration (\(format(actual)) instead of \(format(wanted)))")
                    best.score -= min(0.2, gap / 300)
                } else {
                    best.score += 0.05 * (1 - gap / 5)
                }
            } else if reason == nil {
                reason = L("Unreadable duration")
            }
        }
        // A proposal to review must never come before a sure match.
        let verdict: MatchVerdict = reason.map { .review($0) } ?? .certain
        let score = verdict == .certain ? best.score + 1 : best.score
        return Match(entryKey: target.key, candidate: candidate, verdict: verdict, score: score)
    }

    static func format(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    static func artists(_ text: String) -> [String] {
        let separated = text.replacingOccurrences(
            of: "\\s*(,|;|/|&|\\+|\\s(feat|ft|featuring|vs|x|et|and|with)\\.?\\s)\\s*", with: "\u{1}",
            options: [.regularExpression, .caseInsensitive])
        return separated.split(separator: "\u{1}").map { TextNormalizer.normalize(String($0)) }.filter { !$0.isEmpty }
    }

    /// Comparable artist name: without "The", without spaces, without a YouTube channel suffix.
    fileprivate static func artistKey(_ text: String) -> String {
        var key = TextNormalizer.normalize(text)
        if key.hasPrefix("the ") { key.removeFirst(4) }
        for suffix in ["vevo", " topic"] where key.hasSuffix(suffix) && key.count > suffix.count { key.removeLast(suffix.count) }
        return key.filter { $0 != " " }
    }

    fileprivate static func artistScore(_ target: Target, _ artist: String?) -> Double {
        guard let artist, !artist.isEmpty else { return 0.5 }
        let full = artistKey(artist)
        if full == target.fullArtist { return 1 }
        let names = artists(artist)
        var best = TextNormalizer.similarity(full, target.fullArtist)
        let words = Set(TextNormalizer.tokens(artist))
        for wanted in target.artists {
            for name in names { best = max(best, TextNormalizer.similarity(artistKey(wanted), artistKey(name)) * 0.98) }
            // "Queen" in "Queen Latifah": possible, but to be confirmed.
            if wanted.count >= 3, Set(wanted.split(separator: " ").map(String.init)).isSubset(of: words) { best = max(best, 0.75) }
        }
        return best
    }

    /// The different ways to read a file: its tags, then the plausible splits of its name.
    private static func file(_ candidate: AudioCandidate) -> File {
        var stem = ((candidate.path as NSString).lastPathComponent as NSString).deletingPathExtension
        // "Title (1)": duplicate created by the browser.
        stem = stem.replacingOccurrences(of: "\\s?\\(\\d\\)$", with: "", options: .regularExpression)
        var stems = [stem]
        if let range = stem.range(of: "^\\s*(\\d{1,2}-)?\\d{1,4}\\s*[-_.)\\s]\\s*", options: .regularExpression), range.upperBound < stem.endIndex {
            stems.append(String(stem[range.upperBound...]))
        }
        var readings: [Reading] = []
        if let title = candidate.title, !title.isEmpty {
            readings.append(Reading(title: ParsedTitle(title), artist: candidate.artist))
            readings += split(title, artist: candidate.artist)
        }
        for stem in stems { readings += split(stem, artist: candidate.artist) }
        let words = TitleWords.words("\(candidate.title ?? "") \(stem)")
        var versions = TitleWords.versions.intersection(words)
        for text in [candidate.title ?? "", stem] { versions.formUnion(ParsedTitle(text).versions) }
        return File(candidate: candidate, readings: readings, words: Set(words), versions: versions)
    }

    private static func split(_ raw: String, artist: String?) -> [Reading] {
        var text = raw.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "\\s*[—|]\\s*|\\s+–\\s+", with: " - ", options: .regularExpression)
        // Mentions added at the end of the name by sites and converters.
        let noise = "[\\s\\-(\\[]+(\\d{2,3}\\s?kbps|official(\\s+music)?\\s+(video|audio)|(official\\s+)?lyrics?(\\s+video)?|clip officiel|hd|hq|4k)[)\\]]*\\s*$"
        while let range = text.range(of: noise, options: [.regularExpression, .caseInsensitive]), range.lowerBound > text.startIndex {
            text.removeSubrange(range)
        }
        func pieces(_ separator: String) -> [String] {
            text.components(separatedBy: separator).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let parts = pieces(" - ")
        var readings: [Reading] = []
        if parts.count >= 2 {
            for index in 1..<parts.count {
                readings.append(Reading(title: ParsedTitle(parts[index...].joined(separator: " - ")), artist: parts[index - 1]))
                if index > 1 { readings.append(Reading(title: ParsedTitle(parts[index]), artist: parts[0])) }
            }
            if parts.count > 2 { readings.append(Reading(title: ParsedTitle(parts[1]), artist: parts[0])) }
            readings.append(Reading(title: ParsedTitle(parts[0]), artist: parts[1]))
        } else if let only = parts.first {
            readings.append(Reading(title: ParsedTitle(only), artist: artist))
            // "Artist-Title" without spaces; a hyphen can also belong to the name ("Jay-Z").
            let tight = pieces("-")
            if (2...5).contains(tight.count) {
                for index in 1..<tight.count {
                    readings.append(Reading(title: ParsedTitle(tight[index...].joined(separator: "-")), artist: tight[..<index].joined(separator: "-")))
                }
            }
        }
        return readings
    }
}

public enum DuplicateVerdict: Equatable, Sendable {
    case same
    case doubt(String)
    case different
}

/// A playlist track ready to be compared with others, including from another service.
public struct ComparableTrack: Sendable {
    public let track: Track
    private let target: TrackMatcher.Target

    /// Mentions that only change the length: often the same track for a DJ, who gets to choose.
    private static let lengthOnly: Set<String> = ["extended", "club"]

    public init(_ track: Track) {
        self.track = track
        target = TrackMatcher.Target(key: "", track: track, rejected: [], title: ParsedTitle(track.title),
                                     artists: TrackMatcher.artists(track.artist),
                                     fullArtist: TrackMatcher.artistKey(track.artist), words: [])
    }

    /// Two tracks without a common key cannot be duplicates: no need to compare them.
    var keys: Set<String> {
        var keys: Set<String> = []
        for form in target.title.forms {
            // "The" or "of" would bring everything together: they only count if there is nothing else.
            let telling = form.tokens.subtracting(TitleWords.neutral)
            keys.formUnion(telling.isEmpty ? form.tokens : telling)
            // Start and end make up for a typo or a joined spelling.
            var compact = Substring(form.compact)
            if compact.hasPrefix("the"), compact.count > 5 { compact = compact.dropFirst(3) }
            keys.insert("^\(compact.prefix(3))")
            keys.insert("$\(compact.suffix(3))")
        }
        if let isrc = track.isrc, !isrc.isEmpty { keys.insert("isrc:\(isrc.uppercased())") }
        return keys
    }

    public func compare(to other: ComparableTrack) -> DuplicateVerdict {
        if track.songID == other.track.songID { return .same }
        if let isrc = track.isrc, !isrc.isEmpty, isrc.caseInsensitiveCompare(other.track.isrc ?? "") == .orderedSame { return .same }

        let title = target.title.similarity(to: other.target.title)
        guard title >= 0.75 else { return .different }
        let gap: Double? = if let a = track.duration, let b = other.track.duration, a > 0, b > 0 { abs(a - b) } else { nil }
        let isClose = gap.map { $0 <= 5 } ?? true
        let isIdenticalLength = gap.map { $0 <= 2 } ?? false
        let versions = target.title.versions, otherVersions = other.target.title.versions
        let artist = max(TrackMatcher.artistScore(target, other.track.artist), TrackMatcher.artistScore(other.target, track.artist))

        guard artist >= 0.75 else {
            // A remix is sometimes credited to the original artist, sometimes to the remixer.
            let isSameRemix = title >= 0.95 && !versions.isEmpty && versions == otherVersions && isIdenticalLength
            return isSameRemix ? .doubt(L("Same remix, different artist")) : .different
        }
        let versionGap = versions.symmetricDifference(otherVersions)
        if !versionGap.isEmpty {
            return isIdenticalLength || versionGap.isSubset(of: Self.lengthOnly) ? .doubt(L("Possibly a different version")) : .different
        }
        if target.title.numbers != other.target.title.numbers {
            return isIdenticalLength ? .doubt(L("Number or part to confirm")) : .different
        }
        if title < 0.88 { return isClose ? .doubt(L("Similar title")) : .different }
        if artist < 0.85 { return isClose ? .doubt(L("Artist to confirm")) : .different }
        guard let gap else { return .doubt(L("Unknown duration")) }
        if gap > 5 {
            return .doubt(L("Different duration (\(TrackMatcher.format(track.duration!)) and \(TrackMatcher.format(other.track.duration!)))"))
        }
        return .same
    }
}
