import Foundation

/// Dossier public sur Soulseek, complété par des clics de métronome générés sur place.
/// Beaucoup d'utilisateurs n'envoient rien à qui partage trop peu de fichiers.
public enum ShareBuffer {
    /// Ajoute des clics jusqu'à atteindre `minimum` fichiers. Ne modifie et n'efface jamais un fichier présent.
    @discardableResult
    public static func fill(_ folder: URL, minimum: Int) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var count = 0
        let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
        while let url = walker?.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { count += 1 }
        }
        let clicks = folder.appendingPathComponent("Metronome Clicks")
        var added = 0
        for bpm in 60..<300 where count < minimum {
            let file = clicks.appendingPathComponent("Click \(bpm) BPM.wav")
            guard !fm.fileExists(atPath: file.path) else { continue }
            try fm.createDirectory(at: clicks, withIntermediateDirectories: true)
            try click(bpm: bpm).write(to: file, options: .atomic)
            count += 1
            added += 1
        }
        return added
    }

    /// WAV mono 16 bits d'environ 10 secondes, en mesures de quatre temps entières pour tourner en boucle.
    static func click(bpm: Int, rate: Int = 22_050) -> Data {
        let beat = 60 / Double(bpm)
        let bars = max(1, (10 / (beat * 4)).rounded())
        var samples = [Int16](repeating: 0, count: Int(bars * 4 * beat * Double(rate)))
        for index in 0..<Int(bars) * 4 {
            let start = Int(Double(index) * beat * Double(rate)), pitch = index % 4 == 0 ? 1500.0 : 1000.0
            for offset in 0..<(rate / 25) where start + offset < samples.count {
                let time = Double(offset) / Double(rate)
                samples[start + offset] = Int16(sin(2 * .pi * pitch * time) * exp(-time * 120) * 24_000)
            }
        }
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let size = UInt32(samples.count * 2)
        data.append(Data("RIFF".utf8)); add(36 + size)
        data.append(Data("WAVEfmt ".utf8)); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
        add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8)); add(size)
        samples.forEach { add($0) }
        return data
    }
}
