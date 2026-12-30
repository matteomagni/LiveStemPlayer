import Foundation
import Combine

/// Separa brani in 4 stem (drums, bass, other, vocals) lanciando
/// separa4.py come processo esterno a bassa priorità, un brano alla
/// volta. Ogni brano finito diventa un nuovo stem pack.
///
/// E' un ObservableObject separato dal backend perché l'avanzamento non deve
/// ridisegnare tutto il mixer. Va usato solo dal main thread.
final class StemSeparator: ObservableObject {

    struct Job: Identifiable {
        let id = UUID()
        let songURL: URL
        /// Titolo scelto dall'utente: diventa il nome dello stem pack.
        let name: String
    }

    /// File prodotti da separa4.py. Il numero li mette sui canali 1-4.
    static let stemNames = ["1 drums", "2 bass", "3 other", "4 vocals"]
    static let songExtensions = ["wav", "aif", "aiff", "mp3", "m4a", "flac"]

    @Published private(set) var currentJob: Job? = nil
    @Published private(set) var queuedJobs: [Job] = []
    @Published private(set) var progressText: String = ""
    /// Avanzamento del brano in corso, da 0 a 1.
    @Published private(set) var progress: Double = 0
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var message: String? = nil
    @Published private(set) var messageIsError: Bool = false

    /// Cartella con Python, modello e separa4.py inclusi nell'app.
    var componentsProvider: () -> URL? = { StemSeparator.bundledComponents() }
    /// Cartella StemPacks attiva, letta all'inizio di ogni brano.
    var packsRootProvider: () -> URL? = { nil }
    /// Chiamata quando un nuovo pack e' pronto.
    var onPackReady: (URL) -> Void = { _ in }

    private var process: Process? = nil
    private var isCancellingCurrent = false
    private var pendingLine = ""
    private var lastLine = ""
    private var sleepActivity: NSObjectProtocol? = nil

    var isBusy: Bool { return currentJob != nil }

    // MARK: - Componenti (Python, modello e separa4.py)

    private static let modelPath =
        "models/roformer-model-bs-roformer-sw-by-jarredou/BS-Rofo-SW-Fixed.ckpt"

    /// Cartella StemSeparation dell'app, preparata da build_and_run.sh: in
    /// Contents/Resources di una .app, oppure accanto all'eseguibile.
    static func bundledComponents() -> URL? {
        let fm = FileManager.default
        let folders = [
            Bundle.main.resourceURL,
            Bundle.main.executableURL?.deletingLastPathComponent()
        ]
        return folders
            .compactMap { $0?.appendingPathComponent("StemSeparation", isDirectory: true) }
            .first {
                fm.isExecutableFile(atPath: $0.appendingPathComponent("venv/bin/python").path) &&
                    fm.fileExists(atPath: $0.appendingPathComponent(modelPath).path) &&
                    fm.fileExists(atPath: $0.appendingPathComponent("separa4.py").path)
            }
    }

    /// Nome di cartella valido a partire dal titolo scritto dall'utente.
    static func packName(fromTitle title: String, songURL: URL) -> String {
        func clean(_ text: String) -> String {
            let safe = text
                .components(separatedBy: CharacterSet(charactersIn: "/:").union(.newlines))
                .joined(separator: "-")
                .trimmingCharacters(in: .whitespaces)
            // Un punto iniziale renderebbe il pack invisibile.
            return String(safe.drop { $0 == "." }.prefix(120))
                .trimmingCharacters(in: .whitespaces)
        }
        let name = clean(title)
        if !name.isEmpty { return name }
        let fallback = clean(songURL.deletingPathExtension().lastPathComponent)
        return fallback.isEmpty ? "Brano" : fallback
    }

    // MARK: - Coda

    func enqueue(_ songURL: URL, title: String) {
        message = nil
        messageIsError = false
        queuedJobs.append(Job(
            songURL: songURL,
            name: Self.packName(fromTitle: title, songURL: songURL)
        ))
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

        guard let base = componentsProvider() else {
            queuedJobs = []
            report("Separazione non inclusa in questa build: rilancia build_and_run.sh e controlla i messaggi.", isError: true)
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
            base.appendingPathComponent("venv/bin/python").path,
            base.appendingPathComponent("separa4.py").path,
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
        progress = 0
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
            if clean.hasPrefix("Avanzamento ") {
                if let value = Double(clean.dropFirst("Avanzamento ".count)) {
                    progress = min(max(value, 0), 1)
                }
                continue
            }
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
