import SwiftUI
import AppKit

// MARK: - Barra in alto (Prepare)

struct HeaderView: View {
    @ObservedObject var backend: LiveStemBackend

    var body: some View {
        HStack(spacing: 6) {
            GlyphButton(glyph: RestartGlyph(), label: "Torna all'inizio") {
                self.backend.restartTrack()
            }
            PlayButton(isPlaying: backend.isPlaying, width: 48, height: 28, glyphSize: 13) {
                self.backend.togglePlayPause()
            }
            JumpButtons(backend: backend, height: 28)

            TransportRemainingTimeView(backend: backend, fontSize: 23)
                .padding(.horizontal, 6)

            VStack(alignment: .leading, spacing: 1) {
                Text(backend.loadedPackURL == nil ? "Nessun brano" : backend.loadedPackName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if backend.isFreezingPack && backend.freezeStatusMessage != nil {
                    statusText(backend.freezeStatusMessage ?? "")
                } else if backend.loadedPackURL != nil && backend.hasUnfrozenPrepareChanges {
                    statusText("Modifiche da freezare")
                }
                RecordErrorText(recorder: backend.sessionRecorder)
            }

            Spacer(minLength: 4)

            BPMControl(backend: backend)
                .padding(.trailing, 8)
            ModeSwitch(backend: backend)
            RecordButton(recorder: backend.sessionRecorder, showsLastRecording: true) {
                self.backend.toggleSessionRecording()
            }
            SettingsButton(backend: backend)
        }
        .padding(.horizontal, 12)
    }

    private func statusText(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(Theme.amber)
            .lineLimit(1)
    }
}

// MARK: - Barra in alto (Live-Set)

struct StageHeaderView: View {
    @ObservedObject var backend: LiveStemBackend
    @Binding var showsEQ: Bool

    /// Brano selezionato con Prec./Succ. o, se e' quello in onda, il successivo.
    private var nextLine: String {
        let packs = backend.availablePacks
        let highlighted = backend.highlightedPackIndex
        guard packs.indices.contains(highlighted) else { return "" }
        if packs[highlighted].folderURL != backend.loadedPackURL {
            return "Selezionato: \(packs[highlighted].metadata.packName)"
        }
        guard packs.indices.contains(highlighted + 1) else { return "Ultimo brano" }
        return "Poi: \(packs[highlighted + 1].metadata.packName)"
    }

    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                GlyphButton(
                    glyph: RestartGlyph(), label: "Torna all'inizio",
                    width: 48, height: 56, glyphSize: 18
                ) {
                    self.backend.restartTrack()
                }
                PlayButton(isPlaying: backend.isPlaying, width: 84, height: 56, glyphSize: 22) {
                    self.backend.togglePlayPause()
                }
                JumpButtons(backend: backend, height: 56)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(backend.loadedPackURL == nil ? "Nessun brano" : backend.loadedPackName)
                    .font(.system(size: 32, weight: .bold))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)

                statusLine
                RecordErrorText(recorder: backend.sessionRecorder)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 0) {
                BPMField(backend: backend, fontSize: 30, width: 92)
                Text("BPM")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            }

            TransportRemainingTimeView(backend: backend, fontSize: 62)

            VStack(alignment: .trailing, spacing: 6) {
                ModeSwitch(backend: backend)
                HStack(spacing: 6) {
                    RecordButton(recorder: backend.sessionRecorder, showsLastRecording: false) {
                        self.backend.toggleSessionRecording()
                    }
                    FlatButton(
                        title: "Salva",
                        isDisabled: backend.loadedPackURL == nil || backend.isLoadingPack || backend.isFreezingPack
                    ) {
                        self.backend.saveCurrentPackConfigurationAndFreeze()
                    }
                    FlatButton(
                        title: "EQ",
                        fill: showsEQ ? Theme.blueFill : Theme.control
                    ) {
                        self.showsEQ.toggle()
                    }
                    SettingsButton(backend: backend)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 16)
    }

    private var statusLine: some View {
        let message: String
        let color: Color
        if backend.isLoadingPack {
            message = "Caricamento..."
            color = Theme.amber
        } else if backend.isFreezingPack {
            message = backend.freezeStatusMessage ?? "Salvataggio..."
            color = Theme.amber
        } else if backend.packSaveIsError && backend.packSaveMessage != nil {
            message = backend.packSaveMessage ?? ""
            color = Theme.red
        } else {
            message = nextLine
            color = Theme.dim
        }
        return Text(message)
            .font(.system(size: 14))
            .foregroundColor(color)
            .lineLimit(1)
    }
}

/// Scaletta orizzontale: al massimo cinque brani, intorno a quello selezionato.
struct StageSetlistView: View {
    @ObservedObject var backend: LiveStemBackend

    private static let visibleCount = 5
    private static let height: CGFloat = 46.0

    private var visibleRange: Range<Int> {
        let count = backend.availablePacks.count
        let start = max(0, min(backend.highlightedPackIndex - 2, count - Self.visibleCount))
        return start..<min(count, start + Self.visibleCount)
    }

    var body: some View {
        let isEmpty = backend.availablePacks.isEmpty

        return HStack(spacing: 6) {
            FlatButton(title: "Prec.", height: Self.height, isDisabled: isEmpty) {
                self.backend.selectPreviousPack()
            }

            if isEmpty {
                Text("Nessun brano in scaletta")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.dim)
                    .frame(maxWidth: .infinity)
            } else {
                ForEach(Array(visibleRange), id: \.self) { index in
                    self.songButton(index)
                }
            }

            FlatButton(title: "Succ.", height: Self.height, isDisabled: isEmpty) {
                self.backend.selectNextPack()
            }

            FlatButton(
                title: backend.isLoadingPack ? "Carico..." : "Carica",
                height: Self.height,
                horizontalPadding: 18,
                fontSize: 14,
                fill: Theme.amber,
                textColor: Theme.onAmber,
                isDisabled: backend.isLoadingPack || isEmpty
            ) {
                self.backend.loadHighlightedPack(autoPlay: false)
            }
        }
    }

    private func songButton(_ index: Int) -> some View {
        let packs = backend.availablePacks
        let pack = packs.indices.contains(index) ? packs[index] : nil
        let isLoaded = pack != nil && pack?.folderURL == backend.loadedPackURL
        let isHighlighted = index == backend.highlightedPackIndex
        let bpm = isLoaded ? backend.activePackBPM : (pack?.metadata.bpm ?? 120.0)

        return Button(action: {
            self.backend.highlightedPackIndex = index
            self.backend.loadStemPack(at: index, autoPlay: false)
        }) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(index + 1). \(pack?.metadata.packName ?? "")")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(Theme.text)
                Text(BPMFormat.text(bpm) + " BPM" + (isLoaded ? ", caricato" : ""))
                    .font(.system(size: 11))
                    .foregroundColor(isLoaded ? Theme.amber : Theme.dim)
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.height)
            .background(isLoaded ? Theme.amber.opacity(0.22) : Theme.panel)
            .cornerRadius(7)
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(isHighlighted ? Theme.blue : Color.clear, lineWidth: 2)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(backend.isLoadingPack)
    }
}

// MARK: - Pezzi comuni alle due barre

struct PlayButton: View {
    let isPlaying: Bool
    let width: CGFloat
    let height: CGFloat
    let glyphSize: CGFloat
    let action: () -> Void

    var body: some View {
        // Verde = sta suonando; da fermo resta verde solo il simbolo.
        GlyphButton(
            glyph: PlayPauseGlyph(showsPause: isPlaying),
            label: isPlaying ? "Pausa" : "Play",
            width: width,
            height: height,
            glyphSize: glyphSize,
            fill: isPlaying ? Theme.green : Theme.control,
            glyphColor: isPlaying ? Theme.onGreen : Theme.green,
            action: action
        )
    }
}

struct JumpButtons: View {
    @ObservedObject var backend: LiveStemBackend
    let height: CGFloat

    var body: some View {
        let isDisabled = !backend.hasAnyLoadedStem || backend.isLoadingPack
        return HStack(spacing: 6) {
            FlatButton(title: "-10", height: height, isDisabled: isDisabled) {
                self.backend.jumpTransport(bySeconds: -10)
            }
            FlatButton(title: "+10", height: height, isDisabled: isDisabled) {
                self.backend.jumpTransport(bySeconds: 10)
            }
        }
    }
}

struct ModeSwitch: View {
    @ObservedObject var backend: LiveStemBackend

    var body: some View {
        HStack(spacing: 0) {
            modeButton(.prepare, fill: Theme.modeBlue, textColor: Color.white)
            modeButton(.liveSet, fill: Theme.amber, textColor: Theme.onAmber)
        }
        .padding(2)
        .background(Theme.control)
        .cornerRadius(7)
    }

    private func modeButton(_ mode: MixerOperatingMode, fill: Color, textColor: Color) -> some View {
        let isSelected = backend.operatingMode == mode
        return FlatButton(
            title: mode.displayName,
            height: 26,
            fill: isSelected ? fill : Theme.control,
            textColor: isSelected ? textColor : Theme.text,
            isDisabled: backend.isLoadingPack || backend.isFreezingPack
        ) {
            self.backend.setOperatingMode(mode)
        }
    }
}

// MARK: - BPM

enum BPMFormat {
    static func text(_ bpm: Double) -> String {
        if abs(bpm - bpm.rounded()) < 0.005 {
            return String(format: "%.0f", bpm.rounded())
        }
        if abs(bpm * 10.0 - (bpm * 10.0).rounded()) < 0.05 {
            return String(format: "%.1f", bpm)
        }
        return String(format: "%.2f", bpm)
    }
}

struct BPMField: View {
    let backend: LiveStemBackend
    let fontSize: CGFloat
    let width: CGFloat

    @State private var inputText: String = "120"

    var body: some View {
        TextField(
            "120",
            text: $inputText,
            onEditingChanged: { isEditing in
                if !isEditing {
                    self.commit()
                }
            },
            onCommit: {
                self.commit()
            }
        )
        .textFieldStyle(PlainTextFieldStyle())
        .font(Font.system(size: fontSize, weight: .semibold).monospacedDigit())
        .foregroundColor(Theme.text)
        .multilineTextAlignment(.center)
        .frame(width: width)
        .onAppear {
            self.inputText = BPMFormat.text(self.backend.activePackBPM)
        }
        .onReceive(backend.$activePackBPM) { newBPM in
            self.inputText = BPMFormat.text(newBPM)
        }
    }

    private func commit() {
        let normalized = inputText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if let value = Double(normalized) {
            backend.updateActivePackBPM(value)
        }
        inputText = BPMFormat.text(backend.activePackBPM)
    }
}

struct BPMControl: View {
    @ObservedObject var backend: LiveStemBackend

    var body: some View {
        HStack(spacing: 4) {
            FlatButton(title: "-", horizontalPadding: 9) {
                self.backend.updateActivePackBPM(self.backend.activePackBPM - 1.0)
            }
            BPMField(backend: backend, fontSize: 16, width: 58)
            FlatButton(title: "+", horizontalPadding: 9) {
                self.backend.updateActivePackBPM(self.backend.activePackBPM + 1.0)
            }
            Text("BPM")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .fixedSize()
                .padding(.horizontal, 3)
            FlatButton(
                title: "Auto",
                isDisabled: backend.isLoadingPack || !backend.hasAnyLoadedStem
            ) {
                self.backend.recomputeActivePackBPMFromAudio()
            }
        }
    }
}

// MARK: - Settings

/// Pulsante Settings con le sue due finestre: impostazioni e scelta dei default FX.
struct SettingsButton: View {
    @ObservedObject var backend: LiveStemBackend
    @State private var isSettingsPresented: Bool = false
    @State private var isPickerPresented: Bool = false
    @State private var pickerTarget: LiveStemBackend.DefaultPadFXTarget = .allStems

    var body: some View {
        GlyphButton(glyph: SlidersGlyph(), label: "Settings") {
            self.isSettingsPresented = true
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsModalView(
                backend: self.backend,
                onPickDefaultPadFX: { target in
                    self.pickerTarget = target
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        self.isPickerPresented = true
                    }
                }
            )
            .frame(width: 560, height: 690)
        }
        // Su macOS 10.15 due .sheet sulla stessa vista si annullano a vicenda.
        .background(
            Color.clear.sheet(isPresented: $isPickerPresented) {
                self.defaultFXPicker
            }
        )
    }

    private var defaultFXPicker: some View {
        // IsolatedHost: la finestra non si ricalcola a ogni aggiornamento
        // del backend (meter, clock...).
        IsolatedHost(id: "fx-picker-default-\(pickerTitle)") {
            let target = self.pickerTarget
            return AnyView(
                AUPluginPickerModal(
                    slotTitle: self.pickerTitle,
                    catalog: AUPluginCatalog.shared,
                    // Un AUX ha sempre un effetto.
                    allowNone: target != .aux1 && target != .aux2,
                    onSelect: { choice in
                        switch choice {
                        case .none:
                            self.backend.clearDefaultPadFX(for: target)
                        case .builtIn(let type):
                            self.backend.setDefaultPadFXBuiltIn(type, for: target)
                        case .audioUnit(let component):
                            self.backend.setDefaultPadFXPlugin(component, for: target)
                        }
                    },
                    onClose: {
                        self.isPickerPresented = false
                    }
                )
            )
        }
        .frame(width: 620, height: 540)
    }

    private var pickerTitle: String {
        switch pickerTarget {
        case .allStems: return "DEFAULT PAD FX"
        case .channel(let i): return "DEFAULT PAD FX CHANNEL \(i + 1)"
        case .aux1: return "DEFAULT AUX 1"
        case .aux2: return "DEFAULT AUX 2"
        }
    }
}
