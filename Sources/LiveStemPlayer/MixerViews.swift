import SwiftUI
import AppKit

// MARK: - Mixer (8 canali + master)

struct ReturnSlotInfo {
    let name: String
    let error: String?
    let onChoose: () -> Void
    let onOpenGUI: () -> Void

    /// Effetto dei due ritorni: CH7 = Aux 1, CH8 = Aux 2. nil per gli altri canali.
    static func make(
        for index: Int,
        backend: LiveStemBackend,
        onPick: @escaping (SlotPickerTarget) -> Void
    ) -> ReturnSlotInfo? {
        switch index {
        case 6:
            return ReturnSlotInfo(
                name: backend.aux1PluginName ?? backend.aux1EffectType.defaultDisplayName,
                error: backend.aux1PluginError,
                onChoose: { onPick(.aux1) },
                onOpenGUI: {
                    backend.openAux1GUI(forceGeneric: NSEvent.modifierFlags.contains(.option))
                }
            )
        case 7:
            return ReturnSlotInfo(
                name: backend.aux2PluginName ?? backend.aux2EffectType.defaultDisplayName,
                error: backend.aux2PluginError,
                onChoose: { onPick(.aux2) },
                onOpenGUI: {
                    backend.openAux2GUI(forceGeneric: NSEvent.modifierFlags.contains(.option))
                }
            )
        default:
            return nil
        }
    }
}

/// Aspetto delle strip: compatte con il pannello del canale sotto, oppure
/// grandi e nell'ordine del Launch Control XL.
enum MixerLayout: String {
    case panel
    case stage
}

struct MixerStripsView: View {
    @ObservedObject var backend: LiveStemBackend
    let selection: ChannelSelection
    let layout: MixerLayout
    @ObservedObject var catalog: AUPluginCatalog = .shared

    @State private var pickerTarget: SlotPickerTarget? = nil

    var body: some View {
        VStack(spacing: 8) {
            strips

            if layout == .panel {
                IsolatedHost(id: "channel-panel") {
                    AnyView(
                        ChannelPanelHostRoot(
                            backend: self.backend,
                            selection: self.selection,
                            onPick: { target in self.pickerTarget = target }
                        )
                    )
                }
                .frame(maxWidth: .infinity)
                .frame(height: 268)
            }
        }
        .frame(maxHeight: .infinity)
        .onAppear {
            self.catalog.refresh()
        }
        .sheet(item: $pickerTarget) { target in
            // IsolatedHost: la finestra non si ricalcola a ogni
            // aggiornamento del backend (meter, clock...).
            IsolatedHost(id: target.id) {
                AnyView(
                    AUPluginPickerModal(
                        slotTitle: target.title,
                        catalog: self.catalog,
                        allowNone: target.allowNone,
                        onSelect: { choice in
                            self.handlePick(target, choice)
                        },
                        onClose: {
                            self.pickerTarget = nil
                        }
                    )
                )
            }
            .frame(width: 620, height: 540)
        }
    }

    private var strips: some View {
        HStack(spacing: 5) {
            // Ogni strip vive in un NSHostingView separato: un knob, un fader
            // o un meter che cambia ricalcola il layout SOLO della sua strip,
            // non dell'intera finestra (su macOS 10.15 il layout SwiftUI di
            // stack annidati costa secondi se ricalcolato tutto insieme).
            ForEach(backend.channels) { channel in
                IsolatedHost(id: channel.id) {
                    AnyView(
                        ChannelStripHostRoot(
                            backend: self.backend,
                            channel: channel,
                            selection: self.selection,
                            layout: self.layout
                        )
                    )
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            }

            IsolatedHost(id: "master") {
                AnyView(
                    MasterStripHostRoot(
                        backend: self.backend,
                        onPick: { target in self.pickerTarget = target }
                    )
                )
            }
            .frame(width: 104)
            .frame(maxHeight: .infinity)
        }
        // IsolatedHost costruisce il contenuto una volta sola: con un id
        // diverso le strip si ricreano quando cambia il layout.
        .id(layout)
    }

    private func handlePick(_ target: SlotPickerTarget, _ choice: FXSelectionChoice) {
        switch (target, choice) {
        case (.preInsert(let i), .none):
            backend.clearChannelPreInsert(at: i)
        case (.preInsert(let i), .builtIn(let type)):
            backend.setChannelPreInsertBuiltIn(at: i, type: type)
        case (.preInsert(let i), .audioUnit(let component)):
            backend.setChannelPreInsertPlugin(at: i, component: component)

        case (.insert(let i), .none):
            backend.clearChannelInsert(at: i)
        case (.insert(let i), .builtIn(let type)):
            backend.setChannelInsertBuiltIn(at: i, type: type)
        case (.insert(let i), .audioUnit(let component)):
            backend.setChannelInsertPlugin(at: i, component: component)

        case (.aux1, .builtIn(let type)):
            backend.setAux1EffectType(type)
        case (.aux1, .audioUnit(let component)):
            backend.setAux1Plugin(component)
        case (.aux2, .builtIn(let type)):
            backend.setAux2EffectType(type)
        case (.aux2, .audioUnit(let component)):
            backend.setAux2Plugin(component)

        case (.master, .none):
            backend.clearMasterPlugin()
        case (.master, .builtIn(let type)):
            backend.setMasterBuiltInEffect(type)
        case (.master, .audioUnit(let component)):
            backend.setMasterPlugin(component)

        case (.aux1, .none), (.aux2, .none):
            break
        }
    }
}

// MARK: - Radici dei sotto-alberi isolati (una per strip)

/// Radice di una strip ospitata nel suo NSHostingView. Osserva il backend
/// direttamente, cosi' l'NSHostingView esterno non deve mai riassegnare
/// rootView (riassegnarlo durante un click annullava il gesto dei Button).
struct ChannelStripHostRoot: View {
    @ObservedObject var backend: LiveStemBackend
    let channel: AudioChannelStrip
    let selection: ChannelSelection
    let layout: MixerLayout

    private var returnName: String? {
        ReturnSlotInfo.make(for: channel.index, backend: backend, onPick: { _ in })?.name
    }

    var body: some View {
        Group {
            if layout == .stage {
                StageStripView(channel: channel, backend: backend, returnName: returnName)
            } else {
                CompactStripView(
                    channel: channel,
                    selection: selection,
                    backend: backend,
                    returnName: returnName
                )
            }
        }
    }
}

struct MasterStripHostRoot: View {
    @ObservedObject var backend: LiveStemBackend
    let onPick: (SlotPickerTarget) -> Void

    var body: some View {
        MasterStripView(
            pluginName: backend.masterPluginName,
            pluginError: backend.masterPluginError,
            leftMeter: backend.masterLeftMeter,
            rightMeter: backend.masterRightMeter,
            meterTapPoint: backend.effectiveMeterTapPoint,
            isMeterTapLocked: backend.operatingMode == .liveSet,
            onSelectMeterTap: { self.backend.meterTapPoint = $0 },
            onChoose: { self.onPick(.master) },
            onOpenGUI: {
                self.backend.openMasterGUI(forceGeneric: NSEvent.modifierFlags.contains(.option))
            }
        )
    }
}

// MARK: - Pulsanti comuni delle strip

/// Attivo/Muto e, sui canali con uno stem, Loop.
struct StripPlayButtons: View {
    @ObservedObject var channel: AudioChannelStrip
    let backend: LiveStemBackend
    let height: CGFloat
    let fontSize: CGFloat

    var body: some View {
        HStack(spacing: 4) {
            FlatButton(
                title: channel.isMuted ? "Muto" : "Attivo",
                height: height,
                horizontalPadding: 2,
                fontSize: fontSize,
                fill: channel.isMuted ? Theme.control : Theme.green,
                textColor: channel.isMuted ? Theme.dim : Theme.onGreen,
                expands: true
            ) {
                self.channel.isMuted.toggle()
            }

            if channel.index < 6 {
                FlatButton(
                    title: "Loop",
                    height: height,
                    horizontalPadding: 2,
                    fontSize: fontSize,
                    fill: channel.isLooping ? Theme.violet : Theme.control,
                    textColor: channel.isLooping ? Theme.background : Theme.dim,
                    expands: true,
                    isDisabled: channel.currentFile == nil
                ) {
                    self.backend.toggleChannelLoop(at: self.channel.index)
                }
            }
        }
    }
}

/// Accende o spegne il Pad FX, come la seconda fila di pulsanti del controller.
/// L'effetto si sceglie nel pannello del canale.
struct StripPadButton: View {
    @ObservedObject var channel: AudioChannelStrip
    let height: CGFloat
    let fontSize: CGFloat

    var body: some View {
        let hasError = channel.insertPluginError != nil
        return FlatButton(
            title: channel.insertPluginError ?? channel.insertPluginName ?? "Pad FX",
            height: height,
            horizontalPadding: 5,
            fontSize: fontSize,
            fill: channel.isInsertActive ? Theme.amber : Theme.control,
            textColor: channel.isInsertActive ? Theme.onAmber : (hasError ? Theme.red : Theme.dim),
            expands: true
        ) {
            self.channel.isInsertActive.toggle()
        }
    }
}

// MARK: - Strip compatta

struct CompactStripView: View {
    @ObservedObject var channel: AudioChannelStrip
    @ObservedObject var selection: ChannelSelection
    let backend: LiveStemBackend
    let returnName: String?

    private var isSelected: Bool {
        selection.index == channel.index
    }

    var body: some View {
        VStack(spacing: 6) {
            header

            HStack(spacing: 0) {
                ChannelKnob.aux2.view(for: channel, diameter: 30)
                ChannelKnob.aux1.view(for: channel, diameter: 30)
                ChannelKnob.filter.view(for: channel, diameter: 30)
            }

            ChannelFaderView(channel: channel)

            StripPlayButtons(channel: channel, backend: backend, height: 26, fontSize: 11)
            StripPadButton(channel: channel, height: 24, fontSize: 10.5)
        }
        .padding(7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isSelected ? Theme.blue : Color.clear, lineWidth: 2)
        )
    }

    private var header: some View {
        Button(action: {
            self.selection.index = self.channel.index
        }) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("\(channel.index + 1)")
                    Spacer(minLength: 0)
                    if channel.index >= 6 {
                        Text("Aux \(channel.index - 5)")
                    }
                }
                .font(.system(size: 10.5))
                .foregroundColor(Theme.dim)

                StripNameText(channel: channel, returnName: returnName, fontSize: 13)

                EQCurveShape(channel: channel, pointCount: 40)
                    .stroke(channel.isEQEnabled ? Theme.blue : Theme.dim, lineWidth: 1.5)
                    .frame(height: 28)
                    .frame(maxWidth: .infinity)
                    .background(Theme.well)
                    .cornerRadius(4)
                    .padding(.top, 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

struct StripNameText: View {
    @ObservedObject var channel: AudioChannelStrip
    let returnName: String?
    let fontSize: CGFloat

    var body: some View {
        Text(returnName ?? channel.displayName)
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundColor(
                returnName != nil || channel.currentFile != nil ? Theme.text : Theme.dim
            )
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Strip Live-Set

/// Sotto il gain, i comandi seguono l'ordine del Launch Control XL:
/// Aux 2, Aux 1, Filtro, fader, mute, Pad FX.
struct StageStripView: View {
    @ObservedObject var channel: AudioChannelStrip
    let backend: LiveStemBackend
    let returnName: String?

    var body: some View {
        VStack(spacing: 6) {
            StripNameText(channel: channel, returnName: returnName, fontSize: 16)

            ChannelKnob.gain.view(for: channel, diameter: 42, isHorizontal: true)
            ChannelKnob.aux2.view(for: channel, diameter: 42, isHorizontal: true)
            ChannelKnob.aux1.view(for: channel, diameter: 42, isHorizontal: true)
            ChannelKnob.filter.view(for: channel, diameter: 42, isHorizontal: true)

            ChannelFaderView(channel: channel)

            StripPlayButtons(channel: channel, backend: backend, height: 44, fontSize: 13)
            StripPadButton(channel: channel, height: 44, fontSize: 13)
        }
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .cornerRadius(9)
    }
}

// MARK: - Master

struct MasterStripView: View {
    let pluginName: String?
    let pluginError: String?
    let leftMeter: ChannelMeterModel
    let rightMeter: ChannelMeterModel
    let meterTapPoint: MeterTapPoint
    /// In Live-Set i meter sono bloccati su PRE.
    let isMeterTapLocked: Bool
    let onSelectMeterTap: (MeterTapPoint) -> Void
    let onChoose: () -> Void
    let onOpenGUI: () -> Void

    private let scaleTicks: [Int] = [6, 0, -6, -12, -24, -48]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Master")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.text)

            FlatButton(
                title: pluginError ?? pluginName ?? "Nessun FX",
                height: 24,
                horizontalPadding: 5,
                fontSize: 10.5,
                textColor: pluginError != nil ? Theme.red : (pluginName != nil ? Theme.text : Theme.dim),
                expands: true,
                action: onChoose
            )

            FlatButton(
                title: "Apri",
                height: 24,
                fontSize: 10.5,
                expands: true,
                isDisabled: pluginName == nil,
                action: onOpenGUI
            )

            GeometryReader { geo in
                self.metersContent(height: geo.size.height)
            }
            .frame(maxHeight: .infinity)

            meterTapControl
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .cornerRadius(8)
    }

    @ViewBuilder
    private var meterTapControl: some View {
        if isMeterTapLocked {
            Text("Meter pre")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)
                .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 2) {
                ForEach(MeterTapPoint.allCases, id: \.self) { point in
                    FlatButton(
                        title: point == .pre ? "Pre" : "Post",
                        height: 22,
                        horizontalPadding: 2,
                        fontSize: 11,
                        fill: self.meterTapPoint == point ? Theme.controlLit : Theme.control,
                        textColor: self.meterTapPoint == point ? Theme.text : Theme.dim,
                        expands: true
                    ) {
                        self.onSelectMeterTap(point)
                    }
                }
            }
        }
    }

    private func metersContent(height: CGFloat) -> some View {
        let barHeight = max(40.0, height - 18.0)
        return HStack(alignment: .bottom, spacing: 0) {
            meterColumn(leftMeter, barHeight: barHeight)
            scaleColumn(barHeight: barHeight)
            meterColumn(rightMeter, barHeight: barHeight)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .bottom)
    }

    private func meterColumn(_ meter: ChannelMeterModel, barHeight: CGFloat) -> some View {
        ChannelMeterView(meter: meter, barHeight: barHeight, barWidth: 18.0, peakWidth: 33.0)
    }

    private func scaleColumn(barHeight: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            ForEach(scaleTicks, id: \.self) { db in
                Text(db > 0 ? "+\(db)" : "\(db)")
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dim)
                    .fixedSize()
                    .offset(y: self.tickOffset(db, barHeight: barHeight))
            }
        }
        .frame(width: 20, height: barHeight, alignment: .bottom)
    }

    /// Centra il testo sulla tacca, senza uscire in basso (-48) o in alto (+6).
    private func tickOffset(_ db: Int, barHeight: CGFloat) -> CGFloat {
        let y = CGFloat(Double(db + 48) / 54.0) * barHeight
        return -max(0.0, min(barHeight - 11.0, y - 5.5))
    }
}

// MARK: - Fader + Meter (si adatta all'altezza disponibile)

struct ChannelFaderView: View {
    @ObservedObject var channel: AudioChannelStrip
    private let capHeight: CGFloat = 18.0

    var body: some View {
        GeometryReader { geo in
            self.faderContent(height: geo.size.height)
        }
        .frame(minHeight: 70, maxHeight: .infinity)
    }

    private func faderContent(height: CGFloat) -> some View {
        let sliderHeight = max(44.0, height - 20.0)

        return HStack(alignment: .bottom, spacing: 10) {
            VStack(spacing: 3) {
                Text("\(Int(channel.faderVolume * 100))%")
                    .font(Font.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundColor(Theme.dim)
                    .frame(height: 12)

                faderTrack(sliderHeight: sliderHeight)
            }

            ChannelMeterView(
                meter: channel.meterModel,
                barHeight: sliderHeight - 3.0,
                barWidth: 10.0,
                peakWidth: 40.0
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .bottom)
    }

    private func faderTrack(sliderHeight: CGFloat) -> some View {
        let travel = sliderHeight - capHeight

        return ZStack(alignment: .bottom) {
            Rectangle()
                .fill(Theme.knobTrack)
                .frame(width: 4, height: sliderHeight)
                .cornerRadius(2)

            RoundedRectangle(cornerRadius: 3)
                .fill(Theme.faderCap)
                .frame(width: 32, height: capHeight)
                .overlay(
                    Rectangle()
                        .fill(Theme.background)
                        .frame(width: 32, height: 1.5)
                )
                .offset(y: -CGFloat(channel.faderVolume) * travel)
        }
        .frame(width: 38, height: sliderHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let y = value.location.y - self.capHeight / 2.0
                    let norm = 1.0 - Double(y / max(1.0, travel))
                    self.channel.faderVolume = Float(max(0.0, min(1.0, norm)))
                }
        )
    }
}

struct ChannelMeterView: View {
    @ObservedObject var meter: ChannelMeterModel
    var barHeight: CGFloat = 128.0
    var barWidth: CGFloat = 10.0
    var peakWidth: CGFloat = 46.0

    private let minDB: Float = -48.0
    private let maxDB: Float = 6.0

    private var fillHeight: CGFloat {
        guard meter.levelDB > minDB + 0.1 else { return 0.0 }
        let clamped = max(minDB, min(maxDB, meter.levelDB))
        let norm = CGFloat((clamped - minDB) / (maxDB - minDB))
        return max(2.0, norm * barHeight)
    }

    private var greenThreshold: CGFloat {
        barHeight * (47.0 / 54.0)
    }

    private var yellowSpan: CGFloat {
        barHeight * (1.9 / 54.0)
    }

    private var redSpan: CGFloat {
        max(0, barHeight - greenThreshold - yellowSpan)
    }

    private var zeroDBOffset: CGFloat {
        -(barHeight * (48.0 / 54.0))
    }

    private var formattedPeakText: String {
        if meter.peak2sDB <= -59.5 {
            return "-∞"
        }
        if abs(meter.peak2sDB) < 0.05 {
            return "0.0"
        }
        if meter.peak2sDB > 0.0 {
            return String(format: "+%.1f", meter.peak2sDB)
        }
        return String(format: "%.1f", meter.peak2sDB)
    }

    private var peakTextColor: Color {
        if meter.peak2sDB > 0.3 {
            return .red
        }
        if meter.peak2sDB >= -0.5 {
            return .yellow
        }
        return Theme.dim
    }

    var body: some View {
        VStack(spacing: 3) {
            Text(formattedPeakText)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(peakTextColor)
                .lineLimit(1)
                .frame(width: peakWidth, height: 15)
                .background(Theme.well)
                .cornerRadius(3)

            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Theme.well)
                    .frame(width: barWidth, height: barHeight)

                // Segmenti a dimensione fissa, riempiti con scaleEffect:
                // il livello cambia solo il rendering, mai il layout.
                // (niente .mask: su macOS 10.15 dentro NSHostingView annidati crasha)
                VStack(spacing: 0) {
                    meterSegment(.red, span: redSpan, filled: fillHeight - (greenThreshold + yellowSpan))
                    meterSegment(.yellow, span: yellowSpan, filled: fillHeight - greenThreshold)
                    meterSegment(Theme.green, span: greenThreshold, filled: fillHeight)
                }
                .frame(width: barWidth, height: barHeight)

                Rectangle()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: barWidth + 4, height: 1)
                    .offset(y: zeroDBOffset)
            }
            .frame(width: barWidth + 4, height: barHeight)
        }
    }
}

extension ChannelMeterView {
    fileprivate func meterSegment(_ color: Color, span: CGFloat, filled: CGFloat) -> some View {
        let ratio = span > 0 ? min(1.0, max(0.001, filled / span)) : 0.001
        return Rectangle()
            .fill(color)
            .frame(width: barWidth, height: span)
            .scaleEffect(x: 1.0, y: ratio, anchor: .bottom)
            .opacity(filled > 0 ? 1.0 : 0.0)
    }
}

// MARK: - Beat Shift (una riga + pannellino)

struct ChannelTrackShiftView: View {
    let shiftBeats: Int
    let isDisabled: Bool
    let onShift: (Int) -> Void
    let onReset: () -> Void

    @State private var isPanelOpen: Bool = false

    private var formattedShiftText: String {
        if shiftBeats > 0 {
            return "+\(shiftBeats)/4"
        } else if shiftBeats < 0 {
            return "\(shiftBeats)/4"
        }
        return "0"
    }

    var body: some View {
        Button(action: {
            self.isPanelOpen.toggle()
        }) {
            VStack(spacing: 2) {
                Text("Beat shift")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Text(formattedShiftText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(shiftBeats == 0 ? Theme.text : Theme.amber)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(shiftBeats == 0 ? Theme.control : Theme.amber.opacity(0.20))
            .cornerRadius(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
        .popover(isPresented: $isPanelOpen, arrowEdge: .top) {
            self.panel
        }
    }

    private var panel: some View {
        VStack(spacing: 6) {
            Text("BEAT SHIFT  \(formattedShiftText)")
                .font(.system(size: 11, weight: .bold))

            HStack(spacing: 4) {
                ForEach([-16, -8, -4, -1], id: \.self) { delta in
                    self.shiftButton(delta)
                }
            }

            HStack(spacing: 4) {
                ForEach([16, 8, 4, 1], id: \.self) { delta in
                    self.shiftButton(delta)
                }
            }

            Button(action: onReset) {
                Text("Reset")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(shiftBeats == 0 ? Color.secondary : Color.orange)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background(
                        shiftBeats == 0
                            ? Color.secondary.opacity(0.10)
                            : Color.orange.opacity(0.20)
                    )
                    .cornerRadius(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(shiftBeats == 0)
        }
        .padding(12)
        .frame(width: 214)
    }

    private func shiftButton(_ delta: Int) -> some View {
        Button(action: {
            self.onShift(delta)
        }) {
            Text(delta > 0 ? "+\(delta)" : "\(delta)")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Color.primary)
                .frame(width: 46, height: 30)
                .background(Color.secondary.opacity(0.18))
                .cornerRadius(5)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}
