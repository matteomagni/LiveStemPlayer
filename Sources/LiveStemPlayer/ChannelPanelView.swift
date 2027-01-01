import SwiftUI
import AppKit

/// Canale mostrato nel pannello in basso. Osservato solo da strip e pannello:
/// cambiare canale non ricalcola il resto della finestra.
final class ChannelSelection: ObservableObject {
    @Published var index: Int = 0
}

/// Radice del pannello (un solo NSHostingView, come le strip).
struct ChannelPanelHostRoot: View {
    @ObservedObject var backend: LiveStemBackend
    @ObservedObject var selection: ChannelSelection
    let onPick: (SlotPickerTarget) -> Void

    var body: some View {
        let index = min(max(0, selection.index), max(0, backend.channels.count - 1))
        return Group {
            if index < backend.channels.count {
                ChannelPanelView(
                    channel: backend.channels[index],
                    backend: backend,
                    operatingMode: backend.operatingMode,
                    returnSlot: ReturnSlotInfo.make(for: index, backend: backend, onPick: onPick),
                    onPick: onPick
                )
            }
        }
    }
}

struct ChannelPanelView: View {
    @ObservedObject var channel: AudioChannelStrip
    let backend: LiveStemBackend
    let operatingMode: MixerOperatingMode
    let returnSlot: ReturnSlotInfo?
    let onPick: (SlotPickerTarget) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            inputColumn
                .frame(width: 196)

            Rectangle()
                .fill(Theme.line)
                .frame(width: 1)

            eqColumn
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .cornerRadius(8)
    }

    // MARK: Ingresso, insert e Pad FX

    private var inputColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("\(channel.index + 1). \(returnSlot?.name ?? channel.displayName)")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if channel.index < 6 {
                    FlatButton(title: "+ WAV", height: 24, horizontalPadding: 8, fontSize: 11) {
                        self.pickAudioFile()
                    }
                }
            }
            .frame(height: 24)

            HStack(spacing: 6) {
                ChannelKnob.gain.view(for: channel, diameter: 52)
                    .frame(width: 54)
                ChannelKnob.pan.view(for: channel, diameter: 52)
                    .frame(width: 54)

                if channel.index < 6 {
                    ChannelTrackShiftView(
                        shiftBeats: channel.trackShiftBeats,
                        isDisabled: channel.currentFile == nil,
                        onShift: { delta in
                            self.backend.shiftChannel(at: self.channel.index, byBeats: delta)
                        },
                        onReset: {
                            self.backend.resetChannelShift(at: self.channel.index)
                        }
                    )
                } else {
                    Spacer(minLength: 0)
                }
            }

            if channel.index < 6 {
                preInsertSlot
            } else {
                returnEffectSlot
            }

            padSlot
        }
    }

    private var preInsertSlot: some View {
        let isLive = operatingMode == .liveSet
        let hasPlugin = channel.preInsertPluginName != nil
        let name: String
        let color: Color
        if isLive {
            name = channel.isUsingFrozenAudio ? "Audio freezato" : "Solo in Prepare"
            color = Theme.dim
        } else if let error = channel.preInsertPluginError {
            name = error
            color = Theme.red
        } else {
            name = channel.preInsertPluginName ?? "Scegli effetto..."
            color = hasPlugin ? Theme.text : Theme.dim
        }

        return FXSlotView(
            title: "Insert",
            name: name,
            nameColor: color,
            isOn: channel.isPreInsertActive && hasPlugin,
            litColor: Theme.blue,
            onToggle: hasPlugin
                ? { self.backend.toggleChannelPreInsertActive(at: self.channel.index) }
                : nil,
            isLocked: isLive,
            canOpenGUI: hasPlugin,
            onChoose: { self.onPick(.preInsert(self.channel.index)) },
            onOpenGUI: {
                self.backend.openChannelPreInsertGUI(
                    at: self.channel.index,
                    forceGeneric: NSEvent.modifierFlags.contains(.option)
                )
            }
        )
    }

    private var returnEffectSlot: some View {
        FXSlotView(
            title: channel.index == 6 ? "Effetto Aux 1" : "Effetto Aux 2",
            name: returnSlot?.error ?? returnSlot?.name ?? "",
            nameColor: returnSlot?.error != nil ? Theme.red : Theme.text,
            onChoose: { self.returnSlot?.onChoose() },
            onOpenGUI: { self.returnSlot?.onOpenGUI() }
        )
    }

    private var padSlot: some View {
        FXSlotView(
            title: "Pad FX",
            name: channel.insertPluginError ?? channel.insertPluginName ?? "Scegli effetto...",
            nameColor: channel.insertPluginError != nil
                ? Theme.red
                : (channel.insertPluginName != nil ? Theme.text : Theme.dim),
            isOn: channel.isInsertActive,
            litColor: Theme.amber,
            onToggle: { self.channel.isInsertActive.toggle() },
            canOpenGUI: channel.insertPluginName != nil,
            onChoose: { self.onPick(.insert(self.channel.index)) },
            onOpenGUI: {
                self.backend.openChannelInsertGUI(
                    at: self.channel.index,
                    forceGeneric: NSEvent.modifierFlags.contains(.option)
                )
            }
        )
    }

    private func pickAudioFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        backend.loadSingleChannelFile(at: channel.index, url: url)
    }

    // MARK: EQ

    private var eqColumn: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("Equalizzatore")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer(minLength: 0)
                FlatButton(title: "Azzera", height: 24, fontSize: 11) {
                    self.channel.resetStudioEQToDefaults()
                }
                FlatButton(
                    title: channel.isEQEnabled ? "EQ acceso" : "EQ spento",
                    height: 24,
                    fontSize: 11,
                    fill: channel.isEQEnabled ? Theme.blueFill : Theme.control,
                    textColor: channel.isEQEnabled ? Theme.text : Theme.dim
                ) {
                    self.backend.toggleChannelEQEnabled(at: self.channel.index)
                }
            }

            ZStack {
                Theme.well
                EQGridShape()
                    .stroke(Theme.line, lineWidth: 1)
                EQCurveShape(channel: channel, pointCount: 120)
                    .stroke(channel.isEQEnabled ? Theme.blue : Theme.dim, lineWidth: 2)
            }
            .cornerRadius(6)
            .frame(minHeight: 40, maxHeight: .infinity)

            EQBandsView(channel: channel)
        }
    }
}

// MARK: - Slot effetto: stato, nome (clic = scegli), Apri

struct FXSlotView: View {
    let title: String
    let name: String
    let nameColor: Color
    var isOn: Bool = false
    var litColor: Color = Theme.blue
    /// nil: lo slot non si puo' accendere/spegnere.
    var onToggle: (() -> Void)? = nil
    var isLocked: Bool = false
    var canOpenGUI: Bool = true
    let onChoose: () -> Void
    let onOpenGUI: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)

            HStack(spacing: 4) {
                if onToggle != nil {
                    FlatButton(
                        title: isOn ? "On" : "Off",
                        height: 26,
                        horizontalPadding: 0,
                        fontSize: 11,
                        fill: isOn ? litColor : Theme.control,
                        textColor: isOn ? Theme.onAmber : Theme.dim,
                        expands: true,
                        isDisabled: isLocked
                    ) {
                        self.onToggle?()
                    }
                    .frame(width: 32)
                }

                Button(action: onChoose) {
                    Text(name)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(nameColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 26)
                        .background(Theme.control)
                        .cornerRadius(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isLocked)

                FlatButton(
                    title: "Apri",
                    height: 26,
                    horizontalPadding: 8,
                    fontSize: 11,
                    isDisabled: isLocked || !canOpenGUI,
                    action: onOpenGUI
                )
            }
        }
    }
}

// MARK: - Manopole delle 4 bande EQ

struct EQBandsView: View {
    @ObservedObject var channel: AudioChannelStrip

    private let knobSize: CGFloat = 38.0

    private var isDisabled: Bool {
        !channel.isEQEnabled
    }

    var body: some View {
        HStack(spacing: 14) {
            band("LF") {
                self.gainKnob(self.$channel.lfGainDB)
                self.mappedKnob("Hz", self.$channel.lfFreqHz, AudioChannelStrip.lfFreqStops, 100.0, Self.formatHz)
                self.bellButton(self.$channel.isLFBell)
            }
            band("LMF") {
                self.gainKnob(self.$channel.lmfGainDB)
                self.mappedKnob("kHz", self.$channel.lmfFreqHz, AudioChannelStrip.lmfFreqStops, 1000.0, Self.formatKHz)
                self.mappedKnob("Q", self.$channel.lmfQ, AudioChannelStrip.sslQStops, 1.5, Self.formatQ)
            }
            band("HMF") {
                self.gainKnob(self.$channel.hmfGainDB)
                self.mappedKnob("kHz", self.$channel.hmfFreqHz, AudioChannelStrip.hmfFreqStops, 3000.0, Self.formatKHz)
                self.mappedKnob("Q", self.$channel.hmfQ, AudioChannelStrip.sslQStops, 1.5, Self.formatQ)
            }
            band("HF") {
                self.gainKnob(self.$channel.hfGainDB)
                self.mappedKnob("kHz", self.$channel.hfFreqHz, AudioChannelStrip.hfFreqStops, 8000.0, Self.formatKHz)
                self.bellButton(self.$channel.isHFBell)
            }
        }
    }

    private func band<Content: View>(
        _ title: String,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.text)
            HStack(spacing: 0) {
                content()
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func gainKnob(_ value: Binding<Double>) -> some View {
        let norm = Binding<Double>(
            get: { (max(-15.0, min(15.0, value.wrappedValue)) + 15.0) / 30.0 },
            set: { value.wrappedValue = max(0.0, min(1.0, $0)) * 30.0 - 15.0 }
        )
        return KnobView(
            label: "dB",
            normValue: norm,
            valueText: KnobFormat.signed(value.wrappedValue),
            color: Theme.blue,
            diameter: knobSize,
            isBipolar: true,
            isDisabled: isDisabled,
            onReset: { value.wrappedValue = 0.0 }
        )
    }

    private func mappedKnob(
        _ label: String,
        _ value: Binding<Double>,
        _ stops: [(norm: Double, value: Double)],
        _ defaultValue: Double,
        _ format: (Double) -> String
    ) -> some View {
        let norm = Binding<Double>(
            get: { AudioChannelStrip.sslNormalize(value: value.wrappedValue, stops: stops) },
            set: { value.wrappedValue = AudioChannelStrip.sslInterpolate(norm: $0, stops: stops) }
        )
        return KnobView(
            label: label,
            normValue: norm,
            valueText: format(value.wrappedValue),
            diameter: knobSize,
            isDisabled: isDisabled,
            onReset: { value.wrappedValue = defaultValue }
        )
    }

    private func bellButton(_ isBell: Binding<Bool>) -> some View {
        FlatButton(
            title: isBell.wrappedValue ? "Bell" : "Shelf",
            height: 26,
            horizontalPadding: 7,
            fontSize: 11,
            isDisabled: isDisabled
        ) {
            isBell.wrappedValue.toggle()
        }
        .frame(maxWidth: .infinity)
    }

    private static func formatKHz(_ hz: Double) -> String {
        let khz = hz / 1000.0
        if khz < 1.0 {
            return String(format: ".%02d", Int((khz * 100.0).rounded()))
        }
        return khz >= 10.0 ? String(format: "%.1f", khz) : String(format: "%.2g", khz)
    }

    private static func formatHz(_ hz: Double) -> String {
        String(format: "%.0f", hz.rounded())
    }

    private static func formatQ(_ q: Double) -> String {
        if q < 1.0 {
            return String(format: ".%02d", Int((q * 100.0).rounded()))
        }
        return String(format: "%.1f", q)
    }
}
