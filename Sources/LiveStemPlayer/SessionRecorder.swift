import Foundation
import AVFoundation
import Combine

/// Registra l'uscita master (dopo il Master FX) in un file.
///
/// Riceve l'audio dal tap già usato dai LED master: un nodo accetta un solo tap
/// per bus. Il tap copia soltanto i campioni; conversione e disco stanno su una
/// coda dedicata, così un disco lento non tocca né l'audio né la GUI.
///
/// È un ObservableObject separato dal backend: avviare o fermare la
/// registrazione ridisegna solo il tasto REC.
final class SessionRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var lastRecordingURL: URL?
    @Published private(set) var errorMessage: String?
    /// Inizio della registrazione in corso, per il contatore.
    private(set) var startDate: Date?

    private let writeQueue = DispatchQueue(label: "com.livestemplayer.sessionrecorder", qos: .utility)
    private let lock = NSLock()
    /// Protetto da `lock`: letto dal thread del tap, scritto dal main thread.
    private var activeTake: SessionTakeWriter?
    /// Protetto da `lock`: istante zero finché il file non è allineato.
    private var pendingZeroHostSeconds: Double?

    // MARK: - Impostazioni (valgono dalla registrazione successiva)

    private static let formatDefaultsKey = "LiveStemPlayer.recordingFormat"
    private static let directoryDefaultsKey = "LiveStemPlayer.recordingsDirectoryPath"

    @Published var format = SessionRecordingFormat(
        rawValue: UserDefaults.standard.string(forKey: SessionRecorder.formatDefaultsKey) ?? ""
    ) ?? .wav {
        didSet {
            UserDefaults.standard.set(format.rawValue, forKey: Self.formatDefaultsKey)
        }
    }

    /// Cartella scelta dall'utente; nil = predefinita.
    @Published var customDirectory: URL? = UserDefaults.standard
        .string(forKey: SessionRecorder.directoryDefaultsKey)
        .map { URL(fileURLWithPath: $0, isDirectory: true) } {
        didSet {
            UserDefaults.standard.set(customDirectory?.path, forKey: Self.directoryDefaultsKey)
        }
    }

    var recordingsDirectory: URL {
        return customDirectory ?? Self.defaultDirectory
    }

    /// Falso se la cartella scelta non c'è più, es. disco esterno scollegato.
    var isRecordingsDirectoryAvailable: Bool {
        guard let custom = customDirectory else { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: custom.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Spazio libero sul disco della cartella e tempo registrabile stimato.
    func availableSpace() -> (bytes: Int64, seconds: Double)? {
        guard isRecordingsDirectoryAvailable else { return nil }
        // La cartella predefinita nasce con la prima registrazione: prima di
        // allora si interroga la cartella superiore che esiste.
        var folder = recordingsDirectory
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" {
            folder.deleteLastPathComponent()
        }
        guard let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let bytes = values.volumeAvailableCapacity else { return nil }
        // Il mixer interno lavora a 44,1 kHz.
        let seconds = Double(bytes) / format.estimatedBytesPerSecond(sampleRate: 44_100)
        return (Int64(bytes), seconds)
    }

    static var defaultDirectory: URL {
        let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return music
            .appendingPathComponent("LiveStemPlayer", isDirectory: true)
            .appendingPathComponent("Registrazioni", isDirectory: true)
    }

    private static let nameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }()

    // MARK: - Main thread

    /// Con `alignment` il file inizia esattamente dal tempo zero delle tracce.
    func start(alignment: SessionAlignment? = nil) {
        guard !isRecording else { return }

        let now = Date()
        // Meglio una registrazione nella cartella predefinita che nessuna.
        let directoryAvailable = isRecordingsDirectoryAvailable
        let take = SessionTakeWriter(
            directory: directoryAvailable ? recordingsDirectory : Self.defaultDirectory,
            baseName: "Sessione \(Self.nameFormatter.string(from: now))",
            format: format,
            alignment: alignment
        )
        startDate = now
        errorMessage = directoryAvailable
            ? nil
            : "Cartella scelta non trovata: registro in Musica/LiveStemPlayer/Registrazioni"
        lastRecordingURL = nil

        lock.lock()
        activeTake = take
        pendingZeroHostSeconds = alignment?.zeroHostSeconds
        lock.unlock()

        isRecording = true
        print("[REC] Registrazione avviata")
    }

    func reportCannotStart(_ message: String) {
        guard !isRecording else { return }
        errorMessage = message
    }

    func stop() {
        guard let take = detachActiveTake() else { return }
        isRecording = false
        startDate = nil

        // Accodato dopo tutti i blocchi già consegnati dal tap.
        writeQueue.async {
            take.close()
            let url = take.urls.first
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.isRecording else { return }
                self.lastRecordingURL = url
                if let url = url {
                    print("[REC] Registrazione salvata: \(url.path)")
                } else if self.errorMessage == nil {
                    self.errorMessage = "Nessun audio registrato"
                }
            }
        }
    }

    /// Chiusura dell'app: aspetta che il file sia completo su disco.
    func stopAndWait() {
        let take = detachActiveTake()
        writeQueue.sync {
            take?.close()
        }
    }

    private func detachActiveTake() -> SessionTakeWriter? {
        lock.lock()
        defer { lock.unlock() }
        let take = activeTake
        activeTake = nil
        return take
    }

    private func handleWriteFailure(_ error: Error, take: SessionTakeWriter) {
        lock.lock()
        let isCurrent = activeTake === take
        if isCurrent { activeTake = nil }
        lock.unlock()
        // Blocchi ancora in coda dopo il primo errore: già gestito.
        guard isCurrent else { return }

        take.close()
        let url = take.urls.first
        print("[REC ERROR] \(error.localizedDescription)")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isRecording = false
            self.startDate = nil
            self.lastRecordingURL = url
            self.errorMessage = "REC interrotto. \(error.localizedDescription)"
        }
    }

    // MARK: - Thread del tap

    func process(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime, from node: AVAudioNode?) {
        lock.lock()
        let zero = pendingZeroHostSeconds
        lock.unlock()

        // Solo per i primi blocchi, fuori dal lock.
        var hostSeconds = Self.hostSeconds(of: when)
        if let zero = zero, let raw = hostSeconds {
            let precise = Self.preciseHostSeconds(of: when, raw: raw, renderTime: node?.lastRenderTime)
            hostSeconds = precise
            if precise + Double(buffer.frameLength) / buffer.format.sampleRate > zero {
                print(String(
                    format: "[REC] Allineato al tempo zero (correzione orario del blocco: %.2f ms)",
                    (precise - raw) * 1000
                ))
                lock.lock()
                pendingZeroHostSeconds = nil
                lock.unlock()
            }
        }

        lock.lock()
        defer { lock.unlock() }
        guard let take = activeTake else { return }

        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0, let data = buffer.floatChannelData else { return }

        let left = Self.copy(data[0], frames: frames, stride: buffer.stride)
        let right = channelCount > 1
            ? Self.copy(data[1], frames: frames, stride: buffer.stride)
            : left
        let sampleRate = buffer.format.sampleRate

        // Accodato dentro il lock: STOP non può infilarsi prima di questo blocco.
        writeQueue.async { [weak self] in
            do {
                try take.append(left: left, right: right, sampleRate: sampleRate, hostSeconds: hostSeconds)
            } catch {
                self?.handleWriteFailure(error, take: take)
            }
        }
    }

    private static func hostSeconds(of time: AVAudioTime) -> Double? {
        return time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil
    }

    /// Un blocco del tap raccoglie più cicli di render e il suo hostTime può
    /// riferirsi all'inizio del ciclo, non al primo campione. Il sampleTime è
    /// esatto: lo si converte usando come riferimento l'ultimo render del nodo.
    private static func preciseHostSeconds(
        of when: AVAudioTime,
        raw: Double,
        renderTime: AVAudioTime?
    ) -> Double {
        guard let render = renderTime,
              let renderSeconds = hostSeconds(of: render),
              when.isSampleTimeValid, render.isSampleTimeValid,
              when.sampleRate > 0, when.sampleRate == render.sampleRate else { return raw }
        let precise = renderSeconds + Double(when.sampleTime - render.sampleTime) / when.sampleRate
        // Uno scarto più grande vorrebbe dire riferimenti diversi: non fidarsi.
        return abs(precise - raw) < 0.05 ? precise : raw
    }

    private static func copy(_ source: UnsafeMutablePointer<Float>, frames: Int, stride: Int) -> [Float] {
        if stride == 1 {
            return Array(UnsafeBufferPointer(start: source, count: frames))
        }
        return (0..<frames).map { source[$0 * stride] }
    }
}
