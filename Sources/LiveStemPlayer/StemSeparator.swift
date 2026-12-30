import Foundation
import Combine

/// Separa brani in 4 stem (bass, drums, other, vocals) lanciando
/// Tools/separa4.py come processo esterno a bassa priorità, un brano alla
/// volta. Ogni brano finito diventa un nuovo stem pack.
///
/// E' un ObservableObject separato dal backend perché l'avanzamento non deve
/// ridisegnare tutto il mixer. Va usato solo dal main thread.
final class StemSeparator: ObservableObject {

    struct Job: Identifiable {
        let id = UUID()
        let songURL: URL
        var name: String { return songURL.deletingPathExtension().lastPathComponent }
    }

    static let stemNames = ["bass", "drums", "other", "vocals"]
    static let songExtensions = ["wav", "aif", "aiff", "mp3", "m4a", "flac"]

    @Published private(set) var currentJob: Job? = nil
    @Published private(set) var queuedJobs: [Job] = []
    @Published private(set) var progressText: String = ""
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var message: String? = nil
    @Published private(set) var messageIsError: Bool = false

    /// Cartella StemPacks attiva, letta all'inizio di ogni brano.
    var packsRootProvider: () -> URL? = { nil }
    /// Chiamata quando un nuovo pack e' pronto.
    var onPackReady: (URL) -> Void = { _ in }

    private var process: Process? = nil
    private var isCancellingCurrent = false
    private var pendingLine = ""
    private var lastLine = ""
    private var sleepActivity: NSObjectProtocol? = nil
    private let defaults: UserDefaults

    var isBusy: Bool { return currentJob != nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Componenti (Python + modello)

    private static let baseFolderDefaultsKey = "stemSeparationFolder"
    private static let modelPath =
        "models/roformer-model-bs-roformer-sw-by-jarredou/BS-Rofo-SW-Fixed.ckpt"

    private static func pythonURL(in base: URL) -> URL {
        return base.appendingPathComponent("venv/bin/python")
    }

    static func isValidBaseFolder(_ url: URL) -> Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: pythonURL(in: url).path) &&
            fm.fileExists(atPath: url.appendingPathComponent(modelPath).path)
    }

    /// Cartella LiveStemSeparation: quella scelta dall'utente o ~/LiveStemSeparation.
    var baseFolder: URL? {
        var candidates: [URL] = []
        if let saved = defaults.string(forKey: Self.baseFolderDefaultsKey) {
            candidates.append(URL(fileURLWithPath: saved, isDirectory: true))
        }
        candidates.append(
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("LiveStemSeparation", isDirectory: true)
        )
        return candidates.first { Self.isValidBaseFolder($0) }
    }

    func setBaseFolder(_ url: URL) -> Bool {
        guard Self.isValidBaseFolder(url) else { return false }
        defaults.set(url.path, forKey: Self.baseFolderDefaultsKey)
        return true
    }

    /// separa4.py: nel repo (Tools/), dentro la .app o nella cartella dei componenti.
    private static func scriptURL(base: URL) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("separa4.py"))
        }
        let roots = [
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        ]
        for root in roots {
            var folder = root.standardizedFileURL
            for _ in 0..<6 {
                candidates.append(folder.appendingPathComponent("Tools/separa4.py"))
                folder.deleteLastPathComponent()
            }
        }
        candidates.append(base.appendingPathComponent("separa4.py"))
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    // MARK: - Coda

    func enqueue(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        message = nil
        messageIsError = false
        queuedJobs.append(contentsOf: urls.map { Job(songURL: $0) })
        startNextIfIdle()
    }

    func removeQueued(_ id: UUID) {
        queuedJobs.removeAll { $0.id == id }
    }

    /// Ferma il brano in corso; la coda prosegue con il successivo.
    func cancelCurrent() {
        guard let process = process else { return }
        isCancellingCurrent = true
        progressText = "Annullamento..."
        terminate(process)
    }

    /// In Live-Set la separazione si congela: su un Mac con pochi core
    /// toglierebbe tempo all'audio.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if let process = process, process.isRunning {
            kill(process.processIdentifier, paused ? SIGSTOP : SIGCONT)
        }
        if !paused { startNextIfIdle() }
    }

    /// Alla chiusura dell'app.
    func shutdown() {
        queuedJobs = []
        if let process = process {
            isCancellingCurrent = true
            terminate(process)
        }
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        // Un processo in SIGSTOP riceve il SIGTERM solo quando riparte.
        kill(process.processIdentifier, SIGCONT)
    }

    // MARK: - Esecuzione

    private func startNextIfIdle() {
        guard currentJob == nil, !isPaused, !queuedJobs.isEmpty else { return }
        let job = queuedJobs.removeFirst()

        guard let base = baseFolder, let script = Self.scriptURL(base: base) else {
            queuedJobs = []
            report("Componenti per la separazione non trovati: lancia Tools/installa_separazione.sh.", isError: true)
            return
        }
        guard let root = packsRootProvider() else {
            queuedJobs = []
            report("Cartella StemPacks non trovata. Impostala nelle Impostazioni.", isError: true)
            return
        }

        // Nascosta: la playlist non la vede finché il pack non e' completo.
        let workURL = root.appendingPathComponent(".separazione-\(job.id.uuidString)", isDirectory: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
        process.arguments = [
            "-n", "19",
            Self.pythonURL(in: base).path, script.path,
            job.songURL.path, workURL.path,
            "--models", base.appendingPathComponent("models").path
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PYTHONIOENCODING"] = "utf-8"
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        pendingLine = ""
        lastLine = ""
        isCancellingCurrent = false

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(text) }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            // Piccola attesa: le ultime righe arrivano dalla pipe a parte.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self?.finish(job: job, workURL: workURL, root: root, status: status)
            }
        }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            report("Separazione non avviata: \(error.localizedDescription)", isError: true)
            startNextIfIdle()
            return
        }

        self.process = process
        currentJob = job
        progressText = "Preparazione..."
        if sleepActivity == nil {
            // Il Mac non va in stop da solo durante una coda notturna.
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "Separazione in stem"
            )
        }
        print("[STEMS] Avvio separazione: \(job.songURL.path)")
    }

    private func consume(_ text: String) {
        pendingLine += text
        var lines = pendingLine.components(separatedBy: "\n")
        pendingLine = lines.removeLast()
        for line in lines {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            lastLine = clean
            if clean.hasPrefix("Blocco "), !isCancellingCurrent {
                progressText = clean
            }
        }
    }

    private func finish(job: Job, workURL: URL, root: URL, status: Int32) {
        let fm = FileManager.default
        process = nil
        currentJob = nil
        progressText = ""

        let isComplete = Self.stemNames.allSatisfy {
            fm.fileExists(atPath: workURL.appendingPathComponent("\($0).wav").path)
        }

        if isCancellingCurrent {
            try? fm.removeItem(at: workURL)
            report("Separazione di \"\(job.name)\" annullata.", isError: false)
        } else if status == 0 && isComplete {
            var destination = root.appendingPathComponent(job.name, isDirectory: true)
            var suffix = 2
            while fm.fileExists(atPath: destination.path) {
                destination = root.appendingPathComponent("\(job.name) \(suffix)", isDirectory: true)
                suffix += 1
            }
            do {
                try fm.moveItem(at: workURL, to: destination)
                report("Creato lo stempack \"\(destination.lastPathComponent)\".", isError: false)
                onPackReady(destination)
            } catch {
                report("Stem pronti ma non spostati: \(error.localizedDescription)", isError: true)
            }
        } else {
            try? fm.removeItem(at: workURL)
            let detail = lastLine.isEmpty ? "codice \(status)" : lastLine
            report("Separazione di \"\(job.name)\" fallita: \(detail)", isError: true)
        }

        isCancellingCurrent = false
        startNextIfIdle()
        if currentJob == nil && queuedJobs.isEmpty, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    private func report(_ text: String, isError: Bool) {
        message = text
        messageIsError = isError
        print("[STEMS] \(text)")
    }
}
