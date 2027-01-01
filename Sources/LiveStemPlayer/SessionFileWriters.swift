import Foundation
import CLame
import CFLAC

// Scrittura su disco della registrazione di sessione.
// Solo Foundation e chiamate POSIX: a differenza di FileHandle.write, un disco
// pieno o scollegato diventa un errore gestibile invece di un'eccezione che
// chiuderebbe l'app durante il live.

enum SessionRecordingFormat: String, CaseIterable {
    case wav
    case aiff
    case flac
    case mp3

    var fileExtension: String {
        return self == .aiff ? "aif" : rawValue
    }

    var displayName: String {
        switch self {
        case .wav: return "WAV 24 bit (non compresso)"
        case .aiff: return "AIFF 24 bit (non compresso)"
        case .flac: return "FLAC 24 bit (lossless compresso)"
        case .mp3: return "MP3 320 kbps"
        }
    }

    /// Per la stima del tempo disponibile. Il FLAC dipende dal materiale: si
    /// assume circa il 70% del WAV.
    func estimatedBytesPerSecond(sampleRate: Double) -> Double {
        let pcm = sampleRate * Double(SessionPCMWriter.bytesPerFrame)
        switch self {
        case .wav, .aiff: return pcm
        case .flac: return pcm * 0.7
        case .mp3: return 40_000
        }
    }
}

struct SessionRecordingError: LocalizedError {
    let message: String
    var errorDescription: String? { return message }

    static func posix(_ action: String, _ code: Int32) -> SessionRecordingError {
        return SessionRecordingError(message: "\(action): \(String(cString: strerror(code)))")
    }
}

/// File in sola creazione. `size` conta solo i blocchi scritti per intero:
/// alla chiusura un eventuale blocco incompleto (disco pieno) viene tolto.
final class SessionOutputFile {
    private var fd: Int32
    private(set) var size = 0

    /// nil se il file esiste già: non sovrascrive mai.
    init?(url: URL) throws {
        fd = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        if fd < 0 {
            let code = errno
            if code == EEXIST { return nil }
            throw SessionRecordingError.posix("Impossibile creare il file", code)
        }
    }

    deinit {
        close()
    }

    func append(_ bytes: UnsafeRawBufferPointer) throws {
        try write(bytes, at: size)
        size += bytes.count
    }

    func append(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try append($0) }
    }

    func overwrite(_ bytes: UnsafeRawBufferPointer, at position: Int) throws {
        try write(bytes, at: position)
    }

    func overwrite(_ bytes: [UInt8], at position: Int) throws {
        try bytes.withUnsafeBytes { try write($0, at: position) }
    }

    private func write(_ bytes: UnsafeRawBufferPointer, at position: Int) throws {
        guard let base = bytes.baseAddress else { return }
        var written = 0
        while written < bytes.count {
            let result = pwrite(fd, base + written, bytes.count - written, off_t(position + written))
            if result > 0 {
                written += result
            } else if result == 0 || errno != EINTR {
                throw SessionRecordingError.posix("Scrittura interrotta", result == 0 ? ENOSPC : errno)
            }
        }
    }

    func close() {
        guard fd >= 0 else { return }
        _ = ftruncate(fd, off_t(size))
        _ = fsync(fd)
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
        fd = -1
    }
}

protocol SessionAudioWriter: AnyObject {
    func canAppend(frames: Int) -> Bool
    /// `left` e `right` hanno la stessa lunghezza.
    func append(left: [Float], right: [Float]) throws
    func close()
}

private func int24(_ sample: Float) -> Int32 {
    guard sample.isFinite else { return 0 }
    let scaled = (sample * 8_388_608.0).rounded()
    return Int32(min(max(scaled, -8_388_608.0), 8_388_607.0))
}

// MARK: - WAV / AIFF

/// PCM stereo a 24 bit. L'header viene aggiornato circa ogni secondo, così se
/// l'app si chiude di colpo il file resta leggibile fino a quel punto.
final class SessionPCMWriter: SessionAudioWriter {
    static let bytesPerFrame = 6
    /// Limite di WAV e AIFF (dimensioni a 32 bit).
    static let formatMaxDataBytes = (Int(UInt32.max) - 64) / bytesPerFrame * bytesPerFrame

    private let file: SessionOutputFile
    private let sampleRate: Double
    private let isAIFF: Bool
    private let maxDataBytes: Int
    private var dataBytes = 0
    private var headerDataBytes = 0

    init(file: SessionOutputFile, sampleRate: Double, isAIFF: Bool, maxDataBytes: Int) throws {
        self.file = file
        self.sampleRate = sampleRate
        self.isAIFF = isAIFF
        self.maxDataBytes = maxDataBytes
        try file.append(header())
    }

    func canAppend(frames: Int) -> Bool {
        return dataBytes + frames * Self.bytesPerFrame <= maxDataBytes
    }

    func append(left: [Float], right: [Float]) throws {
        var bytes = [UInt8](repeating: 0, count: left.count * Self.bytesPerFrame)
        let low = isAIFF ? 2 : 0
        let high = isAIFF ? 0 : 2

        func put(_ value: Int32, at offset: Int) {
            bytes[offset + low] = UInt8(truncatingIfNeeded: value)
            bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
            bytes[offset + high] = UInt8(truncatingIfNeeded: value >> 16)
        }
        for i in 0..<left.count {
            put(int24(left[i]), at: i * 6)
            put(int24(right[i]), at: i * 6 + 3)
        }

        try file.append(bytes)
        dataBytes += bytes.count

        if dataBytes - headerDataBytes >= Int(sampleRate) * Self.bytesPerFrame {
            try file.overwrite(header(), at: 0)
            headerDataBytes = dataBytes
        }
    }

    func close() {
        try? file.overwrite(header(), at: 0)
        file.close()
    }

    private func header() -> [UInt8] {
        return isAIFF ? aiffHeader() : wavHeader()
    }

    private func wavHeader() -> [UInt8] {
        func le(_ value: Int, _ count: Int) -> [UInt8] {
            return (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        let rate = Int(sampleRate.rounded())
        var bytes = Array("RIFF".utf8) + le(36 + dataBytes, 4) + Array("WAVEfmt ".utf8)
        bytes += le(16, 4) + le(1, 2) + le(2, 2) + le(rate, 4)
        bytes += le(rate * Self.bytesPerFrame, 4) + le(Self.bytesPerFrame, 2) + le(24, 2)
        bytes += Array("data".utf8) + le(dataBytes, 4)
        return bytes
    }

    private func aiffHeader() -> [UInt8] {
        func be(_ value: Int, _ count: Int) -> [UInt8] {
            return (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        // Frequenza come float a 80 bit: esponente e mantissa a 64 bit.
        let rate = UInt64(sampleRate.rounded())
        let shift = rate.leadingZeroBitCount
        let mantissa = rate << UInt64(shift)

        var bytes = Array("FORM".utf8) + be(46 + dataBytes, 4) + Array("AIFFCOMM".utf8)
        bytes += be(18, 4) + be(2, 2) + be(dataBytes / Self.bytesPerFrame, 4) + be(24, 2)
        bytes += be(16_383 + 63 - shift, 2)
        bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: mantissa >> UInt64($0 * 8)) }
        bytes += Array("SSND".utf8) + be(8 + dataBytes, 4) + be(0, 8)
        return bytes
    }
}

// MARK: - FLAC

final class SessionFLACWriter: SessionAudioWriter {
    private let file: SessionOutputFile
    private var encoder: UnsafeMutablePointer<FLAC__StreamEncoder>?
    private var writeError: Error?
    private var position = 0

    init(file: SessionOutputFile, sampleRate: Double) throws {
        self.file = file
        guard let encoder = FLAC__stream_encoder_new() else {
            throw SessionRecordingError(message: "Encoder FLAC non disponibile")
        }
        self.encoder = encoder
        _ = FLAC__stream_encoder_set_channels(encoder, 2)
        _ = FLAC__stream_encoder_set_bits_per_sample(encoder, 24)
        _ = FLAC__stream_encoder_set_sample_rate(encoder, UInt32(sampleRate.rounded()))
        _ = FLAC__stream_encoder_set_compression_level(encoder, 5)

        let status = FLAC__stream_encoder_init_stream(
            encoder,
            { _, buffer, count, _, _, client in
                let writer = Unmanaged<SessionFLACWriter>.fromOpaque(client!).takeUnretainedValue()
                return writer.write(UnsafeRawBufferPointer(start: buffer, count: count))
                    ? FLAC__STREAM_ENCODER_WRITE_STATUS_OK
                    : FLAC__STREAM_ENCODER_WRITE_STATUS_FATAL_ERROR
            },
            { _, offset, client in
                Unmanaged<SessionFLACWriter>.fromOpaque(client!).takeUnretainedValue().position = Int(offset)
                return FLAC__STREAM_ENCODER_SEEK_STATUS_OK
            },
            { _, offset, client in
                let writer = Unmanaged<SessionFLACWriter>.fromOpaque(client!).takeUnretainedValue()
                offset!.pointee = UInt64(writer.position)
                return FLAC__STREAM_ENCODER_TELL_STATUS_OK
            },
            nil,
            Unmanaged.passUnretained(self).toOpaque()
        )
        guard status == FLAC__STREAM_ENCODER_INIT_STATUS_OK else {
            throw writeError ?? SessionRecordingError(message: "Encoder FLAC non avviato (\(status.rawValue))")
        }
    }

    deinit {
        close()
    }

    func canAppend(frames: Int) -> Bool {
        return true
    }

    func append(left: [Float], right: [Float]) throws {
        guard let encoder = encoder else { return }
        var samples = [Int32](repeating: 0, count: left.count * 2)
        for i in 0..<left.count {
            samples[i * 2] = int24(left[i])
            samples[i * 2 + 1] = int24(right[i])
        }
        if FLAC__stream_encoder_process_interleaved(encoder, samples, UInt32(left.count)) == 0 {
            throw writeError ?? SessionRecordingError(message: "Errore dell'encoder FLAC")
        }
    }

    func close() {
        guard let encoder = encoder else { return }
        self.encoder = nil
        _ = FLAC__stream_encoder_finish(encoder)
        FLAC__stream_encoder_delete(encoder)
        file.close()
    }

    /// L'encoder scrive in coda; torna indietro solo per completare l'header.
    private func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        do {
            if position == file.size {
                try file.append(bytes)
            } else {
                try file.overwrite(bytes, at: position)
            }
            position += bytes.count
            return true
        } catch {
            writeError = error
            return false
        }
    }
}

// MARK: - MP3

/// MP3 a 320 kbps costanti con LAME: macOS decodifica gli MP3 ma non li crea.
final class SessionMP3Writer: SessionAudioWriter {
    private let file: SessionOutputFile
    private var lame: OpaquePointer?

    init(file: SessionOutputFile, sampleRate: Double) throws {
        self.file = file
        guard let lame = lame_init() else {
            throw SessionRecordingError(message: "Encoder MP3 non disponibile")
        }
        self.lame = lame
        let rate = Int32(sampleRate.rounded())
        _ = lame_set_num_channels(lame, 2)
        _ = lame_set_in_samplerate(lame, rate)
        // L'MP3 a 320 kbps esiste solo a 32, 44,1 e 48 kHz.
        _ = lame_set_out_samplerate(lame, [32_000, 44_100, 48_000].first { $0 >= rate } ?? 48_000)
        _ = lame_set_brate(lame, 320)
        _ = lame_set_mode(lame, JOINT_STEREO)
        _ = lame_set_quality(lame, 2)
        guard lame_init_params(lame) >= 0 else {
            throw SessionRecordingError(message: "Encoder MP3 non avviato")
        }
    }

    deinit {
        close()
    }

    func canAppend(frames: Int) -> Bool {
        return true
    }

    func append(left: [Float], right: [Float]) throws {
        guard let lame = lame else { return }
        let safeLeft = left.map(Self.clamp)
        let safeRight = right.map(Self.clamp)
        // Dimensione massima indicata da LAME, raddoppiata per il ricampionamento.
        var output = [UInt8](repeating: 0, count: left.count * 5 / 2 + 7_200)
        let count = lame_encode_buffer_ieee_float(
            lame, safeLeft, safeRight, Int32(left.count), &output, Int32(output.count)
        )
        guard count >= 0 else {
            throw SessionRecordingError(message: "Errore dell'encoder MP3 (\(count))")
        }
        try file.append(Array(output[0..<Int(count)]))
    }

    func close() {
        guard let lame = lame else { return }
        self.lame = nil
        var output = [UInt8](repeating: 0, count: 16_384)
        let count = lame_encode_flush(lame, &output, Int32(output.count))
        if count > 0 {
            try? file.append(Array(output[0..<Int(count)]))
        }
        // Il primo frame è il segnaposto per durata e info di LAME.
        let tagSize = lame_get_lametag_frame(lame, &output, output.count)
        if tagSize > 0, tagSize <= output.count, tagSize <= file.size {
            try? file.overwrite(Array(output[0..<tagSize]), at: 0)
        }
        lame_close(lame)
        file.close()
    }

    private static func clamp(_ sample: Float) -> Float {
        return sample.isFinite ? min(max(sample, -1), 1) : 0
    }
}

// MARK: - Registrazione completa

/// Allineamento del file alle tracce.
struct SessionAlignment {
    /// Istante in cui il tempo zero delle tracce passa dall'uscita master,
    /// ritardo dei plugin compreso.
    let zeroHostSeconds: Double
    /// Silenzio in testa pari al Trim del pack: così il file coincide con i
    /// file originali, che il Trim accorcia solo in riproduzione.
    let leadingSilenceSeconds: Double
}

/// Una registrazione (da REC a STOP). Di norma è un solo file; ne apre un altro
/// ("parte 2", "parte 3"...) se WAV o AIFF arrivano al limite di 4 GB o se
/// cambia la frequenza di campionamento.
final class SessionTakeWriter {
    /// Sotto questa soglia uno scarto fra due blocchi è solo jitter.
    private static let minGapSeconds = 0.05
    /// Protezione da timestamp assurdi: oltre, la pausa viene accorciata.
    private static let maxGapSeconds = 600.0

    private let directory: URL
    private let baseName: String
    private let format: SessionRecordingFormat
    private let maxDataBytes: Int
    private var writer: SessionAudioWriter?
    private var writerSampleRate = 0.0
    private var part = 0
    private var expectedHostSeconds: Double?
    private var pendingAlignment: SessionAlignment?
    private(set) var urls: [URL] = []

    init(
        directory: URL,
        baseName: String,
        format: SessionRecordingFormat,
        alignment: SessionAlignment? = nil,
        maxDataBytes: Int = SessionPCMWriter.formatMaxDataBytes
    ) {
        self.pendingAlignment = alignment
        self.directory = directory
        self.baseName = baseName
        self.format = format
        self.maxDataBytes = maxDataBytes
    }

    /// `hostSeconds` è l'istante di inizio del blocco. Quando l'engine si ferma
    /// (cambio plugin o pack) il buco viene riempito di silenzio, così la durata
    /// del file corrisponde al tempo reale della sessione.
    func append(left: [Float], right: [Float], sampleRate: Double, hostSeconds: Double?) throws {
        guard !left.isEmpty, left.count == right.count, sampleRate > 0 else { return }

        if let alignment = pendingAlignment {
            try appendAligned(
                alignment, left: left, right: right, sampleRate: sampleRate, hostSeconds: hostSeconds
            )
            return
        }

        if let start = hostSeconds, let expected = expectedHostSeconds {
            let gap = min(start - expected, Self.maxGapSeconds)
            if gap > Self.minGapSeconds {
                try appendSilence(frames: Int((gap * sampleRate).rounded()), sampleRate: sampleRate)
            }
        }

        try currentWriter(sampleRate: sampleRate, frames: left.count).append(left: left, right: right)
        expectedHostSeconds = hostSeconds.map { $0 + Double(left.count) / sampleRate }
    }

    /// Primo blocco di una registrazione allineata: scarta quello che precede
    /// il tempo zero oppure, se il blocco inizia dopo, aggiunge il silenzio
    /// mancante. Al campione, senza la tolleranza usata per i buchi.
    private func appendAligned(
        _ alignment: SessionAlignment,
        left: [Float],
        right: [Float],
        sampleRate: Double,
        hostSeconds: Double?
    ) throws {
        let start = hostSeconds ?? alignment.zeroHostSeconds
        let early = ((alignment.zeroHostSeconds - start) * sampleRate).rounded()
        guard early < Double(left.count) else { return }
        pendingAlignment = nil

        let drop = max(0, Int(early))
        let late = max(0, Int(max(early, -Self.maxGapSeconds * sampleRate) * -1))
        let lead = Int((max(0, alignment.leadingSilenceSeconds) * sampleRate).rounded())
        try appendSilence(frames: lead + late, sampleRate: sampleRate)
        try append(
            left: Array(left[drop...]),
            right: Array(right[drop...]),
            sampleRate: sampleRate,
            hostSeconds: hostSeconds.map { $0 + Double(drop) / sampleRate }
        )
    }

    private func appendSilence(frames: Int, sampleRate: Double) throws {
        var missing = frames
        while missing > 0 {
            let silence = [Float](repeating: 0, count: min(missing, 4096))
            try currentWriter(sampleRate: sampleRate, frames: silence.count)
                .append(left: silence, right: silence)
            missing -= silence.count
        }
    }

    func close() {
        writer?.close()
        writer = nil
    }

    private func currentWriter(sampleRate: Double, frames: Int) throws -> SessionAudioWriter {
        if let current = writer, writerSampleRate == sampleRate, current.canAppend(frames: frames) {
            return current
        }
        close()

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        while part < 1000 {
            part += 1
            let name = part == 1 ? baseName : "\(baseName) - parte \(part)"
            let url = directory.appendingPathComponent(name).appendingPathExtension(format.fileExtension)
            guard let file = try SessionOutputFile(url: url) else { continue }
            urls.append(url)

            let created: SessionAudioWriter
            switch format {
            case .wav, .aiff:
                created = try SessionPCMWriter(
                    file: file,
                    sampleRate: sampleRate,
                    isAIFF: format == .aiff,
                    maxDataBytes: maxDataBytes
                )
            case .flac:
                created = try SessionFLACWriter(file: file, sampleRate: sampleRate)
            case .mp3:
                created = try SessionMP3Writer(file: file, sampleRate: sampleRate)
            }
            writer = created
            writerSampleRate = sampleRate
            return created
        }
        throw SessionRecordingError(message: "Troppi file con lo stesso nome")
    }
}
