import SwiftUI
import AVFoundation
import Combine

// MARK: - Posizione del brano / FFWD-RWND

extension LiveStemBackend {
    struct TransportPosition {
        let elapsedSeconds: Double
        let durationSeconds: Double
        let sampleRate: Double

        var remainingSeconds: Double {
            max(0, durationSeconds - elapsedSeconds)
        }
    }

    /// Posizione calcolata su richiesta (niente @Published): leggerla non invalida la UI.
    /// La durata è quella dello stem non in loop più lungo; i canali in loop vengono
    /// ignorati perché la loro posizione "riavvolge" e non dice quanto manca alla fine.
    /// Restituisce nil se non c'è nessuno stem lineare caricato.
    func currentTransportPosition() -> TransportPosition? {
        let nowHostTime = mach_absolute_time()
        var durationFrames: AVAudioFramePosition = 0
        var elapsedFrames: AVAudioFramePosition?
        var sampleRate = 44100.0

        for channel in channels.prefix(6) where !channel.isLooping {
            let totalFrames = channel.totalTimelineFramesCount
            guard totalFrames > 0 else { continue }

            if let buffer = channel.loadedPCMBuffer, buffer.format.sampleRate > 0 {
                sampleRate = buffer.format.sampleRate
            }
            durationFrames = max(durationFrames, totalFrames)

            let frame = isPlaying
                ? channel.currentTimelineFrame(atHostTime: nowHostTime)
                : channel.currentPausedFrame
            if let frame = frame {
                elapsedFrames = max(elapsedFrames ?? 0, frame)
            }
        }

        guard durationFrames > 0 else { return nil }

        let resolvedElapsed: AVAudioFramePosition
        if let elapsed = elapsedFrames {
            resolvedElapsed = min(elapsed, durationFrames)
        } else if isPlaying {
            // In play ma tutti gli stem lineari sono già finiti (restano solo i loop).
            resolvedElapsed = durationFrames
        } else {
            // Fermo, nessuna posizione di pausa: si riparte dall'inizio.
            resolvedElapsed = 0
        }

        return TransportPosition(
            elapsedSeconds: Double(resolvedElapsed) / sampleRate,
            durationSeconds: Double(durationFrames) / sampleRate,
            sampleRate: sampleRate
        )
    }

    /// Tempo da mostrare: quanto manca alla fine del brano oppure, se vanno
    /// avanti solo stem in loop, alla fine del giro del loop più lungo.
    func displayedRemainingTime() -> (seconds: Double, isLoop: Bool)? {
        let nowHostTime = mach_absolute_time()
        var sampleRate = 44100.0
        var stems: [StemProgress] = []

        for channel in channels.prefix(6) {
            let totalFrames = channel.totalTimelineFramesCount
            guard totalFrames > 0 else { continue }

            if let buffer = channel.loadedPCMBuffer, buffer.format.sampleRate > 0 {
                sampleRate = buffer.format.sampleRate
            }
            stems.append(StemProgress(
                isLooping: channel.isLooping,
                totalFrames: totalFrames,
                currentFrame: isPlaying
                    ? channel.currentTimelineFrame(atHostTime: nowHostTime)
                    : channel.currentPausedFrame
            ))
        }

        if let loop = StemProgress.loopToDisplay(in: stems) {
            let remaining = max(0, loop.totalFrames - (loop.currentFrame ?? 0))
            return (Double(remaining) / sampleRate, true)
        }
        return currentTransportPosition().map { ($0.remainingSeconds, false) }
    }

    /// Salta avanti/indietro di `seconds` mantenendo tutti i canali sincronizzati.
    /// In play: pausa sincronizzata, nuova posizione, ripartenza sincronizzata.
    /// Da fermo/in pausa: sposta solo il punto da cui ripartirà il PLAY.
    func jumpTransport(bySeconds seconds: Double) {
        guard !isLoadingPack,
              let position = currentTransportPosition() else {
            return
        }

        let targetSeconds = min(
            max(0, position.elapsedSeconds + seconds),
            position.durationSeconds
        )
        let targetFrame = AVAudioFramePosition((targetSeconds * position.sampleRate).rounded())
        let wasPlaying = isPlaying

        if wasPlaying {
            pauseAll()
        }

        for channel in channels where channel.totalTimelineFramesCount > 0 {
            channel.setPausedTimelineFrame(targetFrame)
        }

        if wasPlaying {
            playAll()
        }
    }
}

/// Avanzamento di uno stem, letto nello stesso istante degli altri.
struct StemProgress: Equatable {
    let isLooping: Bool
    let totalFrames: Int64
    /// nil: fermo all'inizio oppure già finito.
    let currentFrame: Int64?

    /// Il loop di cui mostrare il giro, o nil se va mostrato il tempo del brano.
    static func loopToDisplay(in stems: [StemProgress]) -> StemProgress? {
        let linear = stems.filter { !$0.isLooping }
        if linear.contains(where: { $0.currentFrame != nil }) { return nil }

        let loops = stems.filter { $0.isLooping }
        let running = loops.filter { $0.currentFrame != nil }
        // Tutto fermo all'inizio: se c'è uno stem lineare comanda lui.
        if running.isEmpty && !linear.isEmpty { return nil }
        return (running.isEmpty ? loops : running).max { $0.totalFrames < $1.totalFrames }
    }
}

// MARK: - Tempo rimanente

/// Ha un suo timer e un suo @State: ad ogni tick si ridisegna solo il testo
/// (larghezza fissa, nessun re-layout della barra).
struct TransportRemainingTimeView: View {
    // Non osservato: il backend pubblica spesso e non serve ridisegnare il
    // contatore per ogni cambio; ci pensa il timer qui sotto.
    let backend: LiveStemBackend
    let fontSize: CGFloat

    @State private var text: String = "--:--"
    @State private var isNearEnd: Bool = false
    @State private var isLoop: Bool = false

    // Un timer per ogni istanza (in @State, quindi non ricreato ad ogni init).
    // Condiviso tra le istanze si fermava: passando da Prepare a Live-Set la
    // vista viene sostituita, resta senza iscritti e autoconnect() lo spegne.
    @State private var ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(text)
            .font(Font.system(size: fontSize, weight: .semibold).monospacedDigit())
            .foregroundColor(isLoop ? Theme.violet : (isNearEnd ? Theme.red : Theme.text))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(width: fontSize * 3.7, alignment: .center)
            .onAppear(perform: refresh)
            .onReceive(ticker) { _ in
                self.refresh()
            }
    }

    private func refresh() {
        let time = backend.displayedRemainingTime()
        let remaining = time.map { Int($0.seconds.rounded(.up)) }
        let newText = remaining.map { Self.format($0) } ?? "--:--"
        let newIsLoop = time?.isLoop ?? false
        // La fine di un giro di loop non è la fine del brano: niente rosso.
        let newNearEnd = backend.isPlaying && !newIsLoop && (remaining ?? .max) <= 30

        if newText != text {
            text = newText
        }
        if newIsLoop != isLoop {
            isLoop = newIsLoop
        }
        if newNearEnd != isNearEnd {
            isNearEnd = newNearEnd
        }
    }

    private static func format(_ totalSeconds: Int) -> String {
        let seconds = max(0, totalSeconds)
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 {
            return String(format: "-%d:%02d:%02d", h, m, s)
        }
        return String(format: "-%02d:%02d", m, s)
    }
}
