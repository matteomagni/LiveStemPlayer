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

// MARK: - Header: titolo pack + tempo rimanente + RWND/FFWD

/// Titolo del pack caricato e mini-trasporto [◀◀ 10] -02:15 [10 ▶▶].
/// Il contatore ha un suo timer e un suo @State, così ad ogni tick si ridisegna
/// solo il testo del tempo (larghezza fissa, nessun re-layout dell'header).
struct PackTitleAndClockView: View {
    @ObservedObject var backend: LiveStemBackend

    private static let jumpSeconds: Double = 10

    var body: some View {
        let canJump = backend.hasAnyLoadedStem && !backend.isLoadingPack

        return HStack(spacing: 8) {
            Text(backend.loadedPackURL == nil ? "Nessun pack" : backend.loadedPackName)
                .font(.system(size: 12.5, weight: .bold))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 340, alignment: .leading)

            HStack(spacing: 3) {
                jumpButton(title: "◀◀ 10", disabled: !canJump) {
                    backend.jumpTransport(bySeconds: -Self.jumpSeconds)
                }

                TransportRemainingTimeView(backend: backend)

                jumpButton(title: "10 ▶▶", disabled: !canJump) {
                    backend.jumpTransport(bySeconds: Self.jumpSeconds)
                }
            }
            .padding(3)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)
        }
    }

    private func jumpButton(
        title: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color.primary)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.16))
                .cornerRadius(5)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1.0)
    }
}

struct TransportRemainingTimeView: View {
    // Non osservato: il backend pubblica spesso e non serve ridisegnare il
    // contatore per ogni cambio; ci pensa il timer qui sotto.
    let backend: LiveStemBackend

    @State private var text: String = "--:--"
    @State private var isNearEnd: Bool = false

    // Un solo timer condiviso (statico) per non ricrearlo ad ogni init della view.
    private static let ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .bold, design: .monospaced))
            .foregroundColor(isNearEnd ? Color.red : Color.primary)
            .lineLimit(1)
            .frame(width: 66, alignment: .center)
            .onAppear(perform: refresh)
            .onReceive(Self.ticker) { _ in
                self.refresh()
            }
    }

    private func refresh() {
        let newText: String
        let newNearEnd: Bool

        if let position = backend.currentTransportPosition() {
            let remaining = Int(position.remainingSeconds.rounded(.up))
            newText = Self.format(remaining)
            newNearEnd = backend.isPlaying && remaining <= 30
        } else {
            newText = "--:--"
            newNearEnd = false
        }

        if newText != text {
            text = newText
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
