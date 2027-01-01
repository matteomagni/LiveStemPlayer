import Foundation
import COgg

// Conversione dei file ogg (Vorbis e Opus) in WAV durante l'import: macOS non
// li legge, e cosi' dal vivo l'app suona sempre e solo WAV.
enum OggConverter {
    static let extensions: Set<String> = ["ogg", "oga", "opus"]

    static func isOgg(_ url: URL) -> Bool {
        return extensions.contains(url.pathExtension.lowercased())
    }

    /// Nome nel pack per ogni file audio: gli ogg diventano .wav, con un numero
    /// se un altro file ha gia' lo stesso nome senza estensione.
    static func destinationNames(for files: [URL]) -> [String] {
        func base(_ url: URL) -> String {
            return url.deletingPathExtension().lastPathComponent
        }
        var used = Set(files.filter { !isOgg($0) }.map { base($0).lowercased() })
        return files.map { file in
            guard isOgg(file) else { return file.lastPathComponent }
            var name = base(file)
            var suffix = 2
            while !used.insert(name.lowercased()).inserted {
                name = "\(base(file)) \(suffix)"
                suffix += 1
            }
            return name + ".wav"
        }
    }

    /// WAV float a 32 bit, come gli stem separati e freezati: i picchi oltre
    /// 0 dBFS, normali nei formati compressi, non vengono tagliati.
    static func convertToWAV(from source: URL, to destination: URL) throws {
        func failure(_ reason: String) -> SessionRecordingError {
            return SessionRecordingError(message: "\"\(source.lastPathComponent)\" \(reason)")
        }

        var status: Int32 = 0
        guard let reader = cogg_open(source.path, &status) else {
            throw failure(reason(for: status))
        }
        defer { cogg_close(reader) }

        let channels = Int(cogg_channels(reader))
        let sampleRate = Int(cogg_sample_rate(reader))
        guard channels == 1 || channels == 2 else {
            throw failure("ha \(channels) canali: servono file mono o stereo.")
        }
        guard let file = try SessionOutputFile(url: destination) else {
            throw failure("esiste gia' nello stempack.")
        }
        defer { file.close() }

        let framesPerRead = 8192
        let maxDataBytes = Int(UInt32.max) - 64
        var samples = [Float](repeating: 0, count: framesPerRead * channels)
        var dataBytes = 0

        try file.append(header(channels: channels, sampleRate: sampleRate, dataBytes: 0))
        while true {
            let frames = cogg_read(reader, &samples, Int32(framesPerRead))
            guard frames >= 0 else { throw failure(reason(for: frames)) }
            if frames == 0 { break }

            let byteCount = Int(frames) * channels * MemoryLayout<Float>.size
            guard dataBytes + byteCount <= maxDataBytes else {
                throw failure("e' troppo lungo per un file WAV.")
            }
            try samples.withUnsafeBytes {
                try file.append(UnsafeRawBufferPointer(rebasing: $0[..<byteCount]))
            }
            dataBytes += byteCount
        }
        guard dataBytes > 0 else { throw failure("non contiene audio.") }
        try file.overwrite(header(channels: channels, sampleRate: sampleRate, dataBytes: dataBytes), at: 0)
    }

    private static func reason(for status: Int32) -> String {
        switch status {
        case COGG_ERR_OPEN: return "non si apre."
        case COGG_ERR_FORMAT: return "non e' un ogg Vorbis o Opus."
        case COGG_ERR_CHANGED: return "cambia canali o frequenza a meta' file."
        default: return "e' danneggiato."
        }
    }

    private static func header(channels: Int, sampleRate: Int, dataBytes: Int) -> [UInt8] {
        func le(_ value: Int, _ count: Int) -> [UInt8] {
            return (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        let bytesPerFrame = channels * 4
        var bytes = Array("RIFF".utf8) + le(50 + dataBytes, 4) + Array("WAVEfmt ".utf8)
        // 3 = PCM in virgola mobile, che richiede anche il chunk "fact".
        bytes += le(18, 4) + le(3, 2) + le(channels, 2) + le(sampleRate, 4)
        bytes += le(sampleRate * bytesPerFrame, 4) + le(bytesPerFrame, 2) + le(32, 2) + le(0, 2)
        bytes += Array("fact".utf8) + le(4, 4) + le(dataBytes / bytesPerFrame, 4)
        bytes += Array("data".utf8) + le(dataBytes, 4)
        return bytes
    }
}
