import Foundation

// Scrittura su disco della registrazione di sessione.
// Solo Foundation e chiamate POSIX: a differenza di FileHandle.write, un disco
// pieno o scollegato diventa un errore gestibile invece di un'eccezione che
// chiuderebbe l'app durante il live.

struct SessionRecordingError: LocalizedError {
    let message: String
    var errorDescription: String? { return message }

    static func posix(_ action: String, _ code: Int32) -> SessionRecordingError {
        return SessionRecordingError(message: "\(action): \(String(cString: strerror(code)))")
    }
}

/// File WAV stereo a 24 bit. L'header viene aggiornato circa ogni secondo, così
/// se l'app si chiude di colpo il file resta leggibile fino a quel punto.
final class SessionWAVWriter {
    static let bytesPerFrame = 6
    private static let headerSize = 44
    /// Limite del formato WAV (dimensioni a 32 bit).
    static let formatMaxDataBytes = (Int(UInt32.max) - headerSize) / bytesPerFrame * bytesPerFrame

    let url: URL
    let sampleRate: Double
    private let maxDataBytes: Int
    private var fd: Int32
    private var dataBytes = 0
    private var headerDataBytes = 0

    /// Fallisce con `EEXIST` (nil) se il file esiste già: non sovrascrive mai.
    init?(url: URL, sampleRate: Double, maxDataBytes: Int = SessionWAVWriter.formatMaxDataBytes) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        if descriptor < 0 {
            let code = errno
            if code == EEXIST { return nil }
            throw SessionRecordingError.posix("Impossibile creare il file", code)
        }
        self.url = url
        self.sampleRate = sampleRate
        self.maxDataBytes = maxDataBytes
        self.fd = descriptor
        do {
            try writeAll(header(), at: 0)
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func canAppend(frames: Int) -> Bool {
        return dataBytes + frames * Self.bytesPerFrame <= maxDataBytes
    }

    func append(left: [Float], right: [Float]) throws {
        let frames = min(left.count, right.count)
        var bytes = [UInt8](repeating: 0, count: frames * Self.bytesPerFrame)
        var offset = 0
        for i in 0..<frames {
            for sample in [left[i], right[i]] {
                let value = Self.int24(sample)
                bytes[offset] = UInt8(truncatingIfNeeded: value)
                bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
                bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
                offset += 3
            }
        }
        try appendBytes(bytes)
    }

    func appendSilence(frames: Int) throws {
        try appendBytes([UInt8](repeating: 0, count: frames * Self.bytesPerFrame))
    }

    func close() {
        guard fd >= 0 else { return }
        // Dopo un errore di scrittura toglie l'eventuale blocco incompleto.
        _ = ftruncate(fd, off_t(Self.headerSize + dataBytes))
        try? writeAll(header(), at: 0)
        _ = fsync(fd)
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
        fd = -1
    }

    static func int24(_ sample: Float) -> Int32 {
        guard sample.isFinite else { return 0 }
        let scaled = (sample * 8_388_608.0).rounded()
        return Int32(min(max(scaled, -8_388_608.0), 8_388_607.0))
    }

    private func appendBytes(_ bytes: [UInt8]) throws {
        try writeAll(bytes, at: Self.headerSize + dataBytes)
        dataBytes += bytes.count

        if dataBytes - headerDataBytes >= Int(sampleRate) * Self.bytesPerFrame {
            try writeAll(header(), at: 0)
            headerDataBytes = dataBytes
        }
    }

    private func writeAll(_ bytes: [UInt8], at position: Int) throws {
        try bytes.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let result = pwrite(
                    fd,
                    raw.baseAddress! + written,
                    raw.count - written,
                    off_t(position + written)
                )
                if result > 0 {
                    written += result
                } else if result == 0 || errno != EINTR {
                    throw SessionRecordingError.posix("Scrittura interrotta", result == 0 ? ENOSPC : errno)
                }
            }
        }
    }

    private func header() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Self.headerSize)

        func u32(_ value: Int) {
            let v = UInt32(value)
            bytes += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
        }
        func u16(_ value: Int) {
            bytes += [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
        }

        let rate = Int(sampleRate.rounded())
        bytes += Array("RIFF".utf8)
        u32(Self.headerSize - 8 + dataBytes)
        bytes += Array("WAVEfmt ".utf8)
        u32(16)
        u16(1)
        u16(2)
        u32(rate)
        u32(rate * Self.bytesPerFrame)
        u16(Self.bytesPerFrame)
        u16(24)
        bytes += Array("data".utf8)
        u32(dataBytes)
        return bytes
    }
}

/// Una registrazione (da REC a STOP). Di norma è un solo file; ne apre un altro
/// ("parte 2", "parte 3"...) se il WAV arriva al limite di 4 GB o se cambia la
/// frequenza di campionamento.
final class SessionTakeWriter {
    /// Sotto questa soglia uno scarto fra due blocchi è solo jitter.
    private static let minGapSeconds = 0.05
    /// Protezione da timestamp assurdi: oltre, la pausa viene accorciata.
    private static let maxGapSeconds = 600.0

    private let directory: URL
    private let baseName: String
    private let maxDataBytes: Int
    private var writer: SessionWAVWriter?
    private var part = 0
    private var expectedHostSeconds: Double?
    private(set) var urls: [URL] = []

    init(directory: URL, baseName: String, maxDataBytes: Int = SessionWAVWriter.formatMaxDataBytes) {
        self.directory = directory
        self.baseName = baseName
        self.maxDataBytes = maxDataBytes
    }

    /// `hostSeconds` è l'istante di inizio del blocco. Quando l'engine si ferma
    /// (cambio plugin o pack) il buco viene riempito di silenzio, così la durata
    /// del file corrisponde al tempo reale della sessione.
    func append(left: [Float], right: [Float], sampleRate: Double, hostSeconds: Double?) throws {
        guard !left.isEmpty, sampleRate > 0 else { return }

        if let start = hostSeconds, let expected = expectedHostSeconds {
            let gap = min(start - expected, Self.maxGapSeconds)
            if gap > Self.minGapSeconds {
                var missing = Int((gap * sampleRate).rounded())
                while missing > 0 {
                    let chunk = min(missing, 4096)
                    try currentWriter(sampleRate: sampleRate, frames: chunk).appendSilence(frames: chunk)
                    missing -= chunk
                }
            }
        }

        try currentWriter(sampleRate: sampleRate, frames: left.count).append(left: left, right: right)
        expectedHostSeconds = hostSeconds.map { $0 + Double(left.count) / sampleRate }
    }

    func close() {
        writer?.close()
        writer = nil
    }

    private func currentWriter(sampleRate: Double, frames: Int) throws -> SessionWAVWriter {
        if let current = writer, current.sampleRate == sampleRate, current.canAppend(frames: frames) {
            return current
        }
        close()

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        while part < 1000 {
            part += 1
            let name = part == 1 ? "\(baseName).wav" : "\(baseName) - parte \(part).wav"
            let url = directory.appendingPathComponent(name)
            if let created = try SessionWAVWriter(url: url, sampleRate: sampleRate, maxDataBytes: maxDataBytes) {
                writer = created
                urls.append(url)
                return created
            }
        }
        throw SessionRecordingError(message: "Troppi file con lo stesso nome")
    }
}
