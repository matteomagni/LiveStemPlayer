import SwiftUI
import AppKit
import AVFoundation

struct ContentView: View {
    @ObservedObject var backend: LiveStemBackend

    var body: some View {
        HStack(spacing: 0) {
            LeftTrackLoaderView(backend: backend)
                .frame(width: 168)

            Divider()

            VStack(spacing: 0) {
                HeaderView(backend: backend)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)

                Divider()

                MixerStripsView(backend: backend)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
            }
        }
        .frame(minWidth: 1240, minHeight: 700)
    }
}

// MARK: - Header View

struct HeaderView: View {
    @ObservedObject var backend: LiveStemBackend
    @State private var bpmInputText: String = "120"
    @State private var isSettingsPresented: Bool = false
    @State private var isDefaultPadPickerPresented: Bool = false
    @State private var defaultPadPickerTarget: LiveStemBackend.DefaultPadFXTarget = .allStems

    private func formattedBPM(_ bpm: Double) -> String {
        if abs(bpm - bpm.rounded()) < 0.005 {
            return String(format: "%.0f", bpm.rounded())
        }
        if abs(bpm * 10.0 - (bpm * 10.0).rounded()) < 0.05 {
            return String(format: "%.1f", bpm)
        }
        return String(format: "%.2f", bpm)
    }

    private func commitBPMInput() {
        let normalized = bpmInputText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if let value = Double(normalized) {
            backend.updateActivePackBPM(value)
        }
        bpmInputText = formattedBPM(backend.activePackBPM)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                PackTitleAndClockView(backend: backend)

                Spacer(minLength: 4)

                operatingModeSection

                meterTapSection
                launchControlTemplateSection

                bpmControlSection
                    .sheet(isPresented: $isDefaultPadPickerPresented) {
                        // IsolatedHost: la finestra non si ricalcola a ogni
                        // aggiornamento del backend (meter, clock...).
                        IsolatedHost(id: "fx-picker-default-pad-\(self.defaultPadPickerTitle)") {
                            let target = self.defaultPadPickerTarget
                            return AnyView(
                                AUPluginPickerModal(
                                    slotTitle: self.defaultPadPickerTitle,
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
                                        self.isDefaultPadPickerPresented = false
                                    }
                                )
                            )
                        }
                        .frame(width: 620, height: 540)
                    }

                Button(action: {
                    self.isSettingsPresented = true
                }) {
                    Text("Settings")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Color.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.16))
                        .cornerRadius(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .sheet(isPresented: $isSettingsPresented) {
                    SettingsModalView(
                        backend: self.backend,
                        onPickDefaultPadFX: { target in
                            self.defaultPadPickerTarget = target
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                self.isDefaultPadPickerPresented = true
                            }
                        }
                    )
                    .frame(width: 560, height: 690)
                }
            }

            if backend.isFreezingPack, let freezeMsg = backend.freezeStatusMessage {
                Text(freezeMsg)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color.orange)
                    .lineLimit(1)
            }
        }
    }

    private var defaultPadPickerTitle: String {
        switch defaultPadPickerTarget {
        case .allStems: return "DEFAULT PAD FX"
        case .channel(let i): return "DEFAULT PAD FX CHANNEL \(i + 1)"
        case .aux1: return "DEFAULT AUX 1"
        case .aux2: return "DEFAULT AUX 2"
        }
    }

    private var operatingModeSection: some View {
        let isDisabled = backend.isLoadingPack || backend.isFreezingPack

        return HStack(spacing: 4) {
            modeToggleButton(
                mode: .prepare,
                activeColor: Color.blue,
                isDisabled: isDisabled
            )

            modeToggleButton(
                mode: .liveSet,
                activeColor: Color.orange,
                isDisabled: isDisabled
            )

            if backend.operatingMode == .prepare && backend.loadedPackURL != nil && backend.hasUnfrozenPrepareChanges {
                Text("NON FREEZATO")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(Color.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15))
                    .cornerRadius(4)
            }
        }
        .padding(3)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(6)
    }

    /// Switch globale PRE/POST per i meter dei canali.
    private var meterTapSection: some View {
        HStack(spacing: 2) {
            Text("METER")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundColor(Color.secondary)
                .padding(.horizontal, 3)

            // In Live-Set i meter sono bloccati su PRE: lo switch è disabilitato.
            ForEach(MeterTapPoint.allCases, id: \.self) { point in
                Button(action: {
                    self.backend.meterTapPoint = point
                }) {
                    Text(point.displayName)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(backend.effectiveMeterTapPoint == point ? Color.white : Color.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(backend.effectiveMeterTapPoint == point ? Color.green.opacity(0.8) : Color.clear)
                        .cornerRadius(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(backend.operatingMode == .liveSet)
            }
        }
        .padding(3)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(6)
    }

    /// Template del Launch Control XL a cui mandare i colori dei LED.
    /// Deve essere lo stesso selezionato sul controller.
    private var launchControlTemplateSection: some View {
        HStack(spacing: 2) {
            Text("LED LCXL")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundColor(Color.secondary)
                .padding(.horizontal, 3)

            Picker("", selection: $backend.launchControlLEDTemplate) {
                Text("Off").tag(-1)
                ForEach(0..<8, id: \.self) { index in
                    Text("User \(index + 1)").tag(index)
                }
                ForEach(8..<16, id: \.self) { index in
                    Text("Factory \(index - 7)").tag(index)
                }
            }
            .pickerStyle(PopUpButtonPickerStyle())
            .labelsHidden()
            .frame(width: 92)
        }
        .padding(3)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(6)
    }

    private func modeToggleButton(
        mode: MixerOperatingMode,
        activeColor: Color,
        isDisabled: Bool
    ) -> some View {
        let isSelected = (backend.operatingMode == mode)

        return Button(action: {
            self.backend.setOperatingMode(mode)
        }) {
            Text(mode.displayName)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(isSelected ? activeColor : Color.clear)
                .cornerRadius(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.6 : 1.0)
    }

    private var bpmControlSection: some View {
        HStack(spacing: 6) {
            Text("BPM")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color.secondary)

            Button(action: {
                backend.updateActivePackBPM(backend.activePackBPM - 1.0)
            }) {
                Text("-")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 20, height: 20)
                    .background(Color.secondary.opacity(0.16))
                    .cornerRadius(4)
            }
            .buttonStyle(PlainButtonStyle())

            TextField(
                "120",
                text: $bpmInputText,
                onEditingChanged: { isEditing in
                    if !isEditing {
                        commitBPMInput()
                    }
                },
                onCommit: {
                    commitBPMInput()
                }
            )
            .textFieldStyle(PlainTextFieldStyle())
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(Color.blue)
            .multilineTextAlignment(.center)
            .frame(width: 46, height: 20)
            .background(Color.black.opacity(0.08))
            .cornerRadius(4)

            Button(action: {
                backend.updateActivePackBPM(backend.activePackBPM + 1.0)
            }) {
                Text("+")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 20, height: 20)
                    .background(Color.secondary.opacity(0.16))
                    .cornerRadius(4)
            }
            .buttonStyle(PlainButtonStyle())

            Button(action: {
                backend.recomputeActivePackBPMFromAudio()
            }) {
                Text("AUTO")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(
                        backend.hasAnyLoadedStem && !backend.isLoadingPack
                            ? Color.primary
                            : Color.secondary
                    )
                    .frame(width: 40, height: 20)
                    .background(
                        Color.blue.opacity(
                            backend.hasAnyLoadedStem && !backend.isLoadingPack ? 0.18 : 0.08
                        )
                    )
                    .cornerRadius(4)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(backend.isLoadingPack || !backend.hasAnyLoadedStem)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(6)
        .onAppear {
            bpmInputText = formattedBPM(backend.activePackBPM)
        }
        .onReceive(backend.$activePackBPM) { newBPM in
            bpmInputText = formattedBPM(newBPM)
        }
    }
}

struct SettingsModalView: View {
    @ObservedObject var backend: LiveStemBackend
    let onPickDefaultPadFX: (LiveStemBackend.DefaultPadFXTarget) -> Void
    @Environment(\.presentationMode) var presentationMode

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("SETTINGS")
                    .font(.system(size: 16, weight: .bold))

                Spacer()

                Button("Chiudi") {
                    self.presentationMode.wrappedValue.dismiss()
                }
            }

            Divider()

            // Scorre: su schermi piccoli le impostazioni non ci stanno tutte.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Cartella Stem Packs")
                                .font(.system(size: 12, weight: .bold))

                            Spacer()

                            Text(backend.isUsingCustomStemPacksDirectory ? "Personalizzata" : "Predefinita")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(
                                    backend.isUsingCustomStemPacksDirectory
                                        ? Color.blue
                                        : Color.secondary
                                )
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    backend.isUsingCustomStemPacksDirectory
                                        ? Color.blue.opacity(0.14)
                                        : Color.secondary.opacity(0.12)
                                )
                                .cornerRadius(4)
                        }

                        Text(
                            backend.stemPacksDirectoryPath.isEmpty
                                ? "Nessuna cartella StemPacks configurata o trovata."
                                : backend.stemPacksDirectoryPath
                        )
                        .font(.system(size: 11))
                        .foregroundColor(
                            backend.stemPacksDirectoryPath.isEmpty
                                ? Color.secondary
                                : Color.primary
                        )
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.secondary.opacity(0.08))
                        .cornerRadius(6)

                        if let dirError = backend.stemPacksDirectoryError {
                            Text(dirError)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(Color.red)
                                .lineLimit(2)
                        } else {
                            Text("\(backend.availablePacks.count) stem pack trovati")
                                .font(.system(size: 10))
                                .foregroundColor(Color.secondary)
                        }

                        HStack(spacing: 8) {
                            Button("Scegli cartella...") {
                                self.pickStemPacksFolder()
                            }

                            Button("Ripristina predefinita") {
                                self.backend.resetStemPacksDirectoryToDefault()
                            }
                            .disabled(!backend.isUsingCustomStemPacksDirectory)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Default Pad FX")
                            .font(.system(size: 12, weight: .bold))

                        Text("Effetto messo sul PAD FX quando uno stempack viene caricato per la prima volta. Se poi lo togli, il brano resta senza.")
                            .font(.system(size: 10))
                            .foregroundColor(Color.secondary)
                            .lineLimit(2)

                        defaultPadRow(
                            title: "Default Pad FX (CH1-6)",
                            currentName: backend.defaultPadFXName,
                            target: .allStems
                        )

                        defaultPadRow(
                            title: "Default Pad FX Channel 2",
                            currentName: backend.defaultPadFXCH2Name,
                            target: .channel(1)
                        )

                        Text("Default AUX")
                            .font(.system(size: 12, weight: .bold))
                            .padding(.top, 4)

                        Text("Effetti caricati all'avvio e negli stempack che non hanno ancora AUX salvati.")
                            .font(.system(size: 10))
                            .foregroundColor(Color.secondary)
                            .lineLimit(2)

                        defaultAuxRow(
                            title: "Default AUX 1",
                            chosenName: backend.defaultAux1FXName,
                            factoryName: LiveStemBackend.factoryAux1Name,
                            target: .aux1
                        )

                        defaultAuxRow(
                            title: "Default AUX 2",
                            chosenName: backend.defaultAux2FXName,
                            factoryName: LiveStemBackend.factoryAux2Name,
                            target: .aux2
                        )

                        if let cleanupMessage = backend.insertCleanupStatusMessage {
                            Text(cleanupMessage)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(backend.insertCleanupIsError ? Color.red : Color.green)
                                .lineLimit(2)
                        }
                    }

                    Divider()

                    SessionRecordingSettingsView(recorder: backend.sessionRecorder)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack {
                Spacer()

                Button("Fine") {
                    self.presentationMode.wrappedValue.dismiss()
                }
            }
        }
        .padding(20)
    }

    private func pickStemPacksFolder() {
        let panel = NSOpenPanel()
        panel.title = "Seleziona la cartella degli Stem Packs"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        if !backend.stemPacksDirectoryPath.isEmpty {
            panel.directoryURL = URL(
                fileURLWithPath: backend.stemPacksDirectoryPath,
                isDirectory: true
            )
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }
        backend.setCustomStemPacksDirectory(url)
    }
}

// MARK: - FX Selection & Slot Picker

enum FXSelectionChoice {
    case none
    case builtIn(AuxEffectType)
    case audioUnit(AVAudioUnitComponent)
}

enum SlotPickerTarget: Identifiable {
    case preInsert(Int)
    case insert(Int)
    case aux1
    case aux2
    case master

    var id: String {
        switch self {
        case .preInsert(let i): return "pre-\(i)"
        case .insert(let i): return "ins-\(i)"
        case .aux1: return "aux1"
        case .aux2: return "aux2"
        case .master: return "master"
        }
    }

    var title: String {
        switch self {
        case .preInsert(let i): return "CH \(i + 1) PRE-INSERT (COMP / DYN)"
        case .insert(let i): return "CH \(i + 1) INSERT PAD"
        case .aux1: return "AUX 1"
        case .aux2: return "AUX 2"
        case .master: return "MASTER FX"
        }
    }

    var allowNone: Bool {
        switch self {
        case .aux1, .aux2: return false
        default: return true
        }
    }
}

// MARK: - Strip Style

enum StripStyle {
    static let background = Color(red: 0.12, green: 0.13, blue: 0.15)
    static let dimText = Color(white: 0.55)
    static let preAccent = Color(red: 0.25, green: 0.52, blue: 0.96)
    static let insertAccent = Color.orange
    static let pluginText = Color(red: 0.45, green: 0.70, blue: 1.0)
    static let errorText = Color(red: 1.0, green: 0.45, blue: 0.45)
    static let frozenText = Color(red: 0.45, green: 0.90, blue: 0.55)
    static let knobAccent = Color(red: 0.58, green: 0.38, blue: 0.90)

    /// Un solo diametro per TUTTI i knob della strip (EQ, GAIN, FILTER, AUX).
    /// Con la finestra minima ogni strip e' larga ~107 pt: 3 knob da 28 pt
    /// per riga lasciano ~6-8 pt di aria tra uno e l'altro.
    static let knobDiameter: CGFloat = 28.0
    /// Altezze/raggi comuni dei pulsanti della strip.
    static let smallButtonHeight: CGFloat = 20.0
    static let buttonHeight: CGFloat = 24.0
    static let buttonCorner: CGFloat = 4.0
}

struct StripDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.12))
            .frame(height: 1)
    }
}

enum KnobFormat {
    static func signed(_ v: Double) -> String {
        if abs(v) < 0.05 { return "0.0" }
        return v > 0 ? String(format: "+%.1f", v) : String(format: "%.1f", v)
    }
}

// MARK: - Mixer (8 strips + master)

struct ReturnSlotInfo {
    let tag: String
    let name: String
    let hasCustomPlugin: Bool
    let error: String?
    let onChoose: () -> Void
    let onOpenGUI: () -> Void
}

struct MixerStripsView: View {
    @ObservedObject var backend: LiveStemBackend
    @ObservedObject var catalog: AUPluginCatalog = .shared

    @State private var pickerTarget: SlotPickerTarget? = nil

    var body: some View {
        HStack(spacing: 3) {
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
                            onPick: { target in self.pickerTarget = target }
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
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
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
    let onPick: (SlotPickerTarget) -> Void

    var body: some View {
        ChannelStripContainerView(
            channel: channel,
            operatingMode: backend.operatingMode,
            backend: backend,
            returnSlot: returnSlot(for: channel.index),
            onChoosePreInsert: { self.onPick(.preInsert(self.channel.index)) },
            onChooseInsert: { self.onPick(.insert(self.channel.index)) }
        )
    }

    private func returnSlot(for index: Int) -> ReturnSlotInfo? {
        if index == 6 {
            return ReturnSlotInfo(
                tag: "AUX1",
                name: backend.aux1PluginName ?? backend.aux1EffectType.defaultDisplayName,
                hasCustomPlugin: backend.aux1PluginName != nil,
                error: backend.aux1PluginError,
                onChoose: { self.onPick(.aux1) },
                onOpenGUI: {
                    let forceGeneric = NSEvent.modifierFlags.contains(.option)
                    self.backend.openAux1GUI(forceGeneric: forceGeneric)
                }
            )
        }
        if index == 7 {
            return ReturnSlotInfo(
                tag: "AUX2",
                name: backend.aux2PluginName ?? backend.aux2EffectType.defaultDisplayName,
                hasCustomPlugin: backend.aux2PluginName != nil,
                error: backend.aux2PluginError,
                onChoose: { self.onPick(.aux2) },
                onOpenGUI: {
                    let forceGeneric = NSEvent.modifierFlags.contains(.option)
                    self.backend.openAux2GUI(forceGeneric: forceGeneric)
                }
            )
        }
        return nil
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
            onChoose: { self.onPick(.master) },
            onOpenGUI: {
                let forceGeneric = NSEvent.modifierFlags.contains(.option)
                self.backend.openMasterGUI(forceGeneric: forceGeneric)
            }
        )
    }
}

// MARK: - FX Slot (stesso layout per PRE / PAD / AUX1 / AUX2 / MASTER)

struct StripFXSlotView: View {
    let tag: String
    let name: String
    let nameColor: Color
    var showToggle: Bool = false
    var isOn: Bool = false
    var toggleEnabled: Bool = true
    var accent: Color = Color.blue
    var isLocked: Bool = false
    var canOpenGUI: Bool = true
    var onToggle: () -> Void = {}
    let onChoose: () -> Void
    let onOpenGUI: () -> Void

    static let height: CGFloat = 35.0

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 3) {
                Text(tag)
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundColor(Color(white: 0.5))
                Text(name)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundColor(nameColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .frame(height: 11)

            HStack(spacing: 3) {
                if showToggle {
                    toggleButton
                }
                slotButton("+FX", enabled: !isLocked, action: onChoose)
                slotButton("GUI", enabled: canOpenGUI && !isLocked, action: onOpenGUI)
            }
        }
        .frame(height: StripFXSlotView.height)
        .opacity(isLocked ? 0.55 : 1.0)
    }

    private var toggleButton: some View {
        let lit = isOn && toggleEnabled
        return Button(action: onToggle) {
            Text(isOn ? "ON" : "BYP")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundColor(lit ? Color.white : Color.white.opacity(0.75))
                .frame(width: 28, height: 22)
                .background(lit ? accent : Color.white.opacity(0.14))
                .cornerRadius(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(!toggleEnabled || isLocked)
    }

    private func slotButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(Color.white.opacity(enabled ? 0.9 : 0.35))
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(Color.white.opacity(enabled ? 0.14 : 0.06))
                .cornerRadius(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(!enabled)
    }
}

// MARK: - Channel Strip

struct ChannelStripContainerView: View {
    @ObservedObject var channel: AudioChannelStrip
    let operatingMode: MixerOperatingMode
    let backend: LiveStemBackend
    let returnSlot: ReturnSlotInfo?
    let onChoosePreInsert: () -> Void
    let onChooseInsert: () -> Void

    private var isPreInsertLocked: Bool {
        operatingMode == .liveSet
    }

    var body: some View {
        VStack(spacing: 4) {
            channelHeader
            topSlots
            StripDivider()
            eqAndKnobsSection
            StripDivider()
            ChannelFaderView(channel: channel)
            StripDivider()
            bottomSection
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StripStyle.background)
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    // MARK: Header

    private var channelHeader: some View {
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                Text("CH \(channel.index + 1)")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(.white)

                Spacer(minLength: 2)

                if channel.index < 6 {
                    Button(action: {
                        self.pickAudioFile()
                    }) {
                        Text("+WAV")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(Color(red: 0.45, green: 0.70, blue: 1.0))
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(Color.blue.opacity(0.25))
                            .cornerRadius(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                } else {
                    Text("AUX")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(StripStyle.dimText)
                }
            }

            Text(channel.displayName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(
                    channel.index < 6 && channel.currentFile != nil
                        ? Color.white
                        : StripStyle.dimText
                )
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
        }
    }

    private func pickAudioFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        backend.loadSingleChannelFile(at: channel.index, url: url)
    }

    // MARK: Slots

    private var topSlots: some View {
        VStack(spacing: 4) {
            firstSlot
        }
    }

    @ViewBuilder
    private var firstSlot: some View {
        if channel.index < 6 {
            StripFXSlotView(
                tag: "PRE",
                name: preInsertTitleText,
                nameColor: preInsertTitleColor,
                showToggle: true,
                isOn: channel.isPreInsertActive,
                toggleEnabled: channel.preInsertPluginName != nil,
                accent: StripStyle.preAccent,
                isLocked: isPreInsertLocked,
                canOpenGUI: channel.preInsertPluginName != nil,
                onToggle: {
                    self.backend.toggleChannelPreInsertActive(at: self.channel.index)
                },
                onChoose: onChoosePreInsert,
                onOpenGUI: {
                    let forceGeneric = NSEvent.modifierFlags.contains(.option)
                    self.backend.openChannelPreInsertGUI(
                        at: self.channel.index,
                        forceGeneric: forceGeneric
                    )
                }
            )
        } else if let info = returnSlot {
            StripFXSlotView(
                tag: info.tag,
                name: info.error ?? info.name,
                nameColor: info.error != nil
                    ? StripStyle.errorText
                    : (info.hasCustomPlugin ? StripStyle.pluginText : Color.orange),
                onChoose: info.onChoose,
                onOpenGUI: info.onOpenGUI
            )
        }
    }

    private var insertSlot: some View {
        StripFXSlotView(
            tag: "PAD",
            name: channel.insertPluginError ?? channel.insertPluginName ?? "Nessun FX",
            nameColor: channel.insertPluginError != nil
                ? StripStyle.errorText
                : (channel.insertPluginName != nil ? StripStyle.pluginText : StripStyle.dimText),
            showToggle: true,
            isOn: channel.isInsertActive,
            toggleEnabled: true,
            accent: StripStyle.insertAccent,
            canOpenGUI: channel.insertPluginName != nil,
            onToggle: {
                self.channel.isInsertActive.toggle()
            },
            onChoose: onChooseInsert,
            onOpenGUI: {
                let forceGeneric = NSEvent.modifierFlags.contains(.option)
                self.backend.openChannelInsertGUI(
                    at: self.channel.index,
                    forceGeneric: forceGeneric
                )
            }
        )
    }

    private var preInsertTitleText: String {
        if operatingMode == .liveSet {
            return channel.isUsingFrozenAudio ? "FROZEN AUDIO" : "Pre-Insert (Live)"
        }
        return channel.preInsertPluginError ?? channel.preInsertPluginName ?? "Pre-Insert (Dyn)"
    }

    private var preInsertTitleColor: Color {
        if operatingMode == .liveSet {
            return channel.isUsingFrozenAudio ? StripStyle.frozenText : StripStyle.dimText
        }
        if channel.preInsertPluginError != nil {
            return StripStyle.errorText
        }
        if channel.preInsertPluginName != nil {
            return StripStyle.pluginText
        }
        return StripStyle.dimText
    }

    // MARK: EQ + knobs

    private var eqAndKnobsSection: some View {
        VStack(spacing: 3) {
            // GAIN in cima, sopra EQ e tutti gli altri knob.
            ChannelGainKnobView(channel: channel)
            eqControlBar
            ChannelKnobsView(channel: channel)
        }
    }

    private var eqControlBar: some View {
        HStack(spacing: 3) {
            Button(action: {
                self.backend.toggleChannelEQEnabled(at: self.channel.index)
            }) {
                Text(channel.isEQEnabled ? "EQ ON" : "EQ OFF")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(channel.isEQEnabled ? Color.white : Color.white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: StripStyle.smallButtonHeight)
                    .background(channel.isEQEnabled ? Color.green : Color.white.opacity(0.14))
                    .cornerRadius(StripStyle.buttonCorner)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            Button(action: {
                self.channel.resetStudioEQToDefaults()
            }) {
                Text("0dB")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(Color.white.opacity(0.85))
                    .frame(width: 34, height: StripStyle.smallButtonHeight)
                    .background(Color.white.opacity(0.14))
                    .cornerRadius(StripStyle.buttonCorner)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
        }
        .frame(height: StripStyle.smallButtonHeight)
    }

    // MARK: Bottom

    private var bottomSection: some View {
        VStack(spacing: 4) {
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
                Text("AUX RETURN")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundColor(StripStyle.dimText)
                    .frame(height: StripStyle.buttonHeight)
            }

            HStack(spacing: 4) {
                muteButton
                if channel.index < 6 {
                    loopButton
                }
            }

            // PAD FX in fondo alla strip (post-mute, pre-fader).
            insertSlot
        }
    }

    private var muteButton: some View {
        Button(action: {
            self.channel.isMuted.toggle()
        }) {
            Text(channel.isMuted ? "mute" : "MUTE")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(channel.isMuted ? Color.white.opacity(0.75) : Color.white)
                .frame(maxWidth: .infinity)
                .frame(height: StripStyle.buttonHeight)
                .background(channel.isMuted ? Color.white.opacity(0.14) : Color.green)
                .cornerRadius(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var loopButton: some View {
        Button(action: {
            self.backend.toggleChannelLoop(at: self.channel.index)
        }) {
            Text(channel.isLooping ? "LOOP" : "loop")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(channel.isLooping ? Color.white : Color.white.opacity(0.75))
                .frame(maxWidth: .infinity)
                .frame(height: StripStyle.buttonHeight)
                .background(channel.isLooping ? Color.purple : Color.white.opacity(0.14))
                .cornerRadius(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(channel.currentFile == nil)
        .opacity(channel.currentFile == nil ? 0.5 : 1.0)
    }
}

// MARK: - Master Strip (9a strip)

struct MasterStripView: View {
    let pluginName: String?
    let pluginError: String?
    let leftMeter: ChannelMeterModel
    let rightMeter: ChannelMeterModel
    let onChoose: () -> Void
    let onOpenGUI: () -> Void

    private let scaleTicks: [Int] = [6, 0, -6, -12, -24, -48]

    var body: some View {
        VStack(spacing: 4) {
            VStack(spacing: 2) {
                HStack {
                    Text("MASTER")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white)
                    Spacer(minLength: 2)
                }
                Text("Main Out")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(StripStyle.dimText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
            }

            VStack(spacing: 4) {
                StripFXSlotView(
                    tag: "FX",
                    name: pluginError ?? pluginName ?? "Bypass",
                    nameColor: pluginError != nil
                        ? StripStyle.errorText
                        : (pluginName != nil ? StripStyle.pluginText : StripStyle.dimText),
                    canOpenGUI: pluginName != nil,
                    onChoose: onChoose,
                    onOpenGUI: onOpenGUI
                )
            }

            StripDivider()

            GeometryReader { geo in
                self.metersContent(height: geo.size.height)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StripStyle.background)
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private func metersContent(height: CGFloat) -> some View {
        let barHeight = max(60.0, height - 34.0)
        return HStack(alignment: .bottom, spacing: 4) {
            meterColumn(label: "L", meter: leftMeter, barHeight: barHeight)
            scaleColumn(barHeight: barHeight)
            meterColumn(label: "R", meter: rightMeter, barHeight: barHeight)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .bottom)
    }

    private func meterColumn(label: String, meter: ChannelMeterModel, barHeight: CGFloat) -> some View {
        VStack(spacing: 2) {
            ChannelMeterView(meter: meter, barHeight: barHeight, barWidth: 20.0, peakWidth: 36.0)
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(StripStyle.dimText)
                .frame(height: 12)
        }
    }

    private func scaleColumn(barHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 18)
            ZStack(alignment: .bottom) {
                ForEach(scaleTicks, id: \.self) { db in
                    Text(db > 0 ? "+\(db)" : "\(db)")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(StripStyle.dimText)
                        .offset(y: 4.0 - CGFloat(Double(db + 48) / 54.0) * barHeight)
                }
            }
            .frame(width: 20, height: barHeight)
            Color.clear.frame(height: 14)
        }
    }
}

// MARK: - Knob (stesso design EQ per tutti)

struct StripKnobView: View {
    let label: String
    @Binding var normValue: Double
    let valueText: String
    let capColor: Color
    var labelColor: Color = Color(white: 0.62)
    var diameter: CGFloat = StripStyle.knobDiameter
    var isHighlighted: Bool = false
    var isDisabled: Bool = false
    let onReset: () -> Void

    static let labelHeight: CGFloat = 10.0
    static let valueHeight: CGFloat = 11.0
    /// Altezza fissa di una cella knob (etichetta + knob + valore): tutte le
    /// righe di knob, e le celle TYPE dell'EQ, hanno la stessa altezza.
    static var cellHeight: CGFloat {
        labelHeight + 1.0 + StripStyle.knobDiameter + 1.0 + valueHeight
    }

    var body: some View {
        VStack(spacing: 1) {
            Text(label)
                .font(.system(size: 7.5, weight: .bold))
                .foregroundColor(labelColor)
                .lineLimit(1)
                .frame(height: StripKnobView.labelHeight)

            knobFace

            Text(valueText)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundColor(isHighlighted ? Color.orange : Color.white)
                .lineLimit(1)
                .frame(height: StripKnobView.valueHeight)
        }
        .frame(maxWidth: .infinity)
        .frame(height: StripKnobView.cellHeight)
        .contentShape(Rectangle())
        .overlay(
            KnobInputOverlay(
                range: 0.0...1.0,
                isDisabled: isDisabled,
                getValue: { self.normValue },
                setValue: { self.normValue = $0 },
                onReset: onReset
            )
        )
    }

    private var knobFace: some View {
        let capDiameter = diameter - 5.0
        let pointerHeight = diameter * 0.32
        let pointerOffset = -((capDiameter / 2.0) - (pointerHeight / 2.0) - 1.0)
        let angle = -135.0 + max(0.0, min(1.0, normValue)) * 270.0

        return ZStack {
            Circle()
                .fill(Color(white: 0.28))
                .frame(width: diameter, height: diameter)

            Circle()
                .stroke(Color.white.opacity(0.30), lineWidth: 1.0)
                .frame(width: diameter, height: diameter)

            Circle()
                .fill(capColor)
                .frame(width: capDiameter, height: capDiameter)

            Rectangle()
                .fill(Color.white)
                .frame(width: 2.2, height: pointerHeight)
                .offset(y: pointerOffset)
                .rotationEffect(.degrees(angle))
        }
        .frame(width: diameter, height: diameter)
        .opacity(isDisabled ? 0.5 : 1.0)
    }
}

// MARK: - Gain / Filter / Aux knobs

struct ChannelGainKnobView: View {
    @ObservedObject var channel: AudioChannelStrip

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            // Larghezza di una colonna della griglia EQ: l'area di trascinamento
            // resta sul knob e non occupa tutta la riga.
            StripLinearKnob.make(
                label: "GAIN",
                value: $channel.gainValue,
                range: -12.0...12.0,
                defaultValue: 0.0,
                text: KnobFormat.signed(channel.gainValue)
            )
            .frame(width: 44)
            Spacer(minLength: 0)
        }
    }
}

struct ChannelKnobsView: View {
    @ObservedObject var channel: AudioChannelStrip

    var body: some View {
        VStack(spacing: 3) {
            SSL4000EQPanelView(channel: channel)

            // FILTER + mandate sulla stessa griglia a 3 colonne dell'EQ.
            HStack(spacing: 0) {
                StripLinearKnob.make(
                    label: "FILTER",
                    value: $channel.filterValue,
                    range: 0.0...100.0,
                    defaultValue: 50.0,
                    text: String(format: "%.0f", channel.filterValue)
                )
                StripLinearKnob.make(
                    label: channel.index == 7 ? "J37 FBK" : "AUX 2",
                    value: $channel.aux2Value,
                    range: 0.0...100.0,
                    defaultValue: 0.0,
                    text: String(format: "%.0f", channel.aux2Value)
                )
                StripLinearKnob.make(
                    label: channel.index == 7 ? "J37 TIME" : "AUX 1",
                    value: $channel.aux1Value,
                    range: channel.index == 7 ? 0.0...1000.0 : 0.0...100.0,
                    defaultValue: channel.index == 7 ? 254.0 : 0.0,
                    text: String(format: "%.0f", channel.aux1Value)
                )
            }
            .padding(.horizontal, 2)
        }
    }
}

enum StripLinearKnob {
    static func make(
        label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        defaultValue: Double,
        text: String
    ) -> some View {
        let span = max(1e-9, range.upperBound - range.lowerBound)
        let norm = Binding<Double>(
            get: { (value.wrappedValue - range.lowerBound) / span },
            set: { value.wrappedValue = range.lowerBound + max(0.0, min(1.0, $0)) * span }
        )

        return StripKnobView(
            label: label,
            normValue: norm,
            valueText: text,
            capColor: StripStyle.knobAccent,
            labelColor: Color(red: 0.75, green: 0.62, blue: 1.0),
            onReset: { value.wrappedValue = defaultValue }
        )
    }
}

// MARK: - SSL 4000E EQ (4 bande, una riga ciascuna)

struct SSL4000EQPanelView: View {
    @ObservedObject var channel: AudioChannelStrip

    private let knobSize: CGFloat = StripStyle.knobDiameter
    private let hfColor = Color(red: 0.76, green: 0.16, blue: 0.18)
    private let hmfColor = Color(red: 0.14, green: 0.50, blue: 0.24)
    private let lmfColor = Color(red: 0.15, green: 0.44, blue: 0.78)
    private let lfColor = Color(red: 0.58, green: 0.34, blue: 0.16)

    private var eqDisabled: Bool {
        !channel.isEQEnabled
    }

    var body: some View {
        VStack(spacing: 3) {
            hfRow
            panelDivider
            hmfRow
            panelDivider
            lmfRow
            panelDivider
            lfRow
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.25))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.10), lineWidth: 1.0)
        )
        .opacity(eqDisabled ? 0.5 : 1.0)
    }

    private var panelDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.14))
            .frame(height: 1)
    }

    private var hfRow: some View {
        HStack(spacing: 0) {
            gainKnob(label: "HF", value: $channel.hfGainDB, cap: hfColor,
                     labelColor: Color(red: 0.98, green: 0.45, blue: 0.45))
            mappedKnob(label: "kHz", value: $channel.hfFreqHz,
                       stops: AudioChannelStrip.hfFreqStops, defaultValue: 8000.0,
                       cap: hfColor, format: Self.formatKHzShort)
            bellCell(isBell: $channel.isHFBell)
        }
    }

    private var hmfRow: some View {
        HStack(spacing: 0) {
            gainKnob(label: "HMF", value: $channel.hmfGainDB, cap: hmfColor,
                     labelColor: Color(red: 0.42, green: 0.88, blue: 0.54))
            mappedKnob(label: "kHz", value: $channel.hmfFreqHz,
                       stops: AudioChannelStrip.hmfFreqStops, defaultValue: 3000.0,
                       cap: hmfColor, format: Self.formatKHzShort)
            mappedKnob(label: "Q", value: $channel.hmfQ,
                       stops: AudioChannelStrip.sslQStops, defaultValue: 1.5,
                       cap: hmfColor, format: Self.formatQ)
        }
    }

    private var lmfRow: some View {
        HStack(spacing: 0) {
            gainKnob(label: "LMF", value: $channel.lmfGainDB, cap: lmfColor,
                     labelColor: Color(red: 0.46, green: 0.74, blue: 1.0))
            mappedKnob(label: "kHz", value: $channel.lmfFreqHz,
                       stops: AudioChannelStrip.lmfFreqStops, defaultValue: 1000.0,
                       cap: lmfColor, format: Self.formatKHzShort)
            mappedKnob(label: "Q", value: $channel.lmfQ,
                       stops: AudioChannelStrip.sslQStops, defaultValue: 1.5,
                       cap: lmfColor, format: Self.formatQ)
        }
    }

    private var lfRow: some View {
        HStack(spacing: 0) {
            gainKnob(label: "LF", value: $channel.lfGainDB, cap: lfColor,
                     labelColor: Color(red: 0.92, green: 0.65, blue: 0.36))
            mappedKnob(label: "Hz", value: $channel.lfFreqHz,
                       stops: AudioChannelStrip.lfFreqStops, defaultValue: 100.0,
                       cap: lfColor, format: Self.formatHz)
            bellCell(isBell: $channel.isLFBell)
        }
    }

    private func gainKnob(
        label: String,
        value: Binding<Double>,
        cap: Color,
        labelColor: Color
    ) -> some View {
        let norm = Binding<Double>(
            get: { (max(-15.0, min(15.0, value.wrappedValue)) + 15.0) / 30.0 },
            set: { value.wrappedValue = max(0.0, min(1.0, $0)) * 30.0 - 15.0 }
        )

        return StripKnobView(
            label: label,
            normValue: norm,
            valueText: KnobFormat.signed(value.wrappedValue),
            capColor: cap,
            labelColor: labelColor,
            diameter: knobSize,
            isHighlighted: abs(value.wrappedValue) >= 0.05,
            isDisabled: eqDisabled,
            onReset: { value.wrappedValue = 0.0 }
        )
    }

    private func mappedKnob(
        label: String,
        value: Binding<Double>,
        stops: [(norm: Double, value: Double)],
        defaultValue: Double,
        cap: Color,
        format: (Double) -> String
    ) -> some View {
        let norm = Binding<Double>(
            get: { AudioChannelStrip.sslNormalize(value: value.wrappedValue, stops: stops) },
            set: { value.wrappedValue = AudioChannelStrip.sslInterpolate(norm: $0, stops: stops) }
        )

        return StripKnobView(
            label: label,
            normValue: norm,
            valueText: format(value.wrappedValue),
            capColor: cap,
            diameter: knobSize,
            isDisabled: eqDisabled,
            onReset: { value.wrappedValue = defaultValue }
        )
    }

    private func bellCell(isBell: Binding<Bool>) -> some View {
        VStack(spacing: 1) {
            Text("TYPE")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundColor(Color(white: 0.62))
                .frame(height: StripKnobView.labelHeight)

            Spacer(minLength: 0)

            Button(action: {
                isBell.wrappedValue.toggle()
            }) {
                Text(isBell.wrappedValue ? "BELL" : "SHLF")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(Color.black)
                    .frame(width: 30, height: StripStyle.smallButtonHeight)
                    .background(
                        isBell.wrappedValue
                            ? Color(red: 0.96, green: 0.80, blue: 0.34)
                            : Color(white: 0.76)
                    )
                    .cornerRadius(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(eqDisabled)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .frame(height: StripKnobView.cellHeight)
    }

    private static func formatKHzShort(_ hz: Double) -> String {
        let khz = hz / 1000.0
        if khz < 1.0 {
            return String(format: ".%02d", Int((khz * 100.0).rounded()))
        }
        if khz >= 10.0 {
            return String(format: "%.1f", khz)
        }
        return String(format: "%.2g", khz)
    }

    private static func formatHz(_ hz: Double) -> String {
        return String(format: "%.0f", hz.rounded())
    }

    private static func formatQ(_ q: Double) -> String {
        if q < 1.0 {
            return String(format: ".%02d", Int((q * 100.0).rounded()))
        }
        return String(format: "%.1f", q)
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
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(StripStyle.dimText)
                    .frame(height: 12)

                faderTrack(sliderHeight: sliderHeight)
            }

            ChannelMeterView(
                meter: channel.meterModel,
                barHeight: sliderHeight - 3.0,
                barWidth: 14.0,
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
                .fill(Color.white.opacity(0.18))
                .frame(width: 6, height: sliderHeight)
                .cornerRadius(3)

            RoundedRectangle(cornerRadius: 3)
                .fill(Color.blue)
                .frame(width: 32, height: capHeight)
                .overlay(
                    Rectangle()
                        .fill(Color.white.opacity(0.7))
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
        if meter.peak2sDB > -59.5 {
            return .green
        }
        return .secondary
    }

    var body: some View {
        VStack(spacing: 3) {
            Text(formattedPeakText)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(peakTextColor)
                .lineLimit(1)
                .frame(width: peakWidth, height: 15)
                .background(Color.black.opacity(0.8))
                .cornerRadius(3)
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(peakTextColor.opacity(0.45), lineWidth: 0.8)
                )

            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.black.opacity(0.8))
                    .frame(width: barWidth, height: barHeight)

                // Segmenti a dimensione fissa, riempiti con scaleEffect:
                // il livello cambia solo il rendering, mai il layout.
                // (niente .mask: su macOS 10.15 dentro NSHostingView annidati crasha)
                VStack(spacing: 0) {
                    meterSegment(.red, span: redSpan, filled: fillHeight - (greenThreshold + yellowSpan))
                    meterSegment(.yellow, span: yellowSpan, filled: fillHeight - greenThreshold)
                    meterSegment(.green, span: greenThreshold, filled: fillHeight)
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
            HStack(spacing: 4) {
                Text("BEAT SHIFT")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(StripStyle.dimText)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Text(formattedShiftText)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(shiftBeats == 0 ? Color.white.opacity(0.85) : Color.orange)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(height: StripStyle.buttonHeight)
            .background(shiftBeats == 0 ? Color.white.opacity(0.08) : Color.orange.opacity(0.20))
            .cornerRadius(4)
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

private struct FXCatalogEntry: Identifiable {
    let id: String
    let choice: FXSelectionChoice
    let name: String
    let manufacturer: String
    let searchIndex: String
    let category: String
    let isBuiltIn: Bool
    /// Chiave per i preferiti; nil per le voci che non si possono segnare (Bypass).
    let favoriteKey: String?
}

// MARK: - AU Plugin Picker Modal

struct AUPluginPickerModal: View {
    let slotTitle: String
    /// NON osservato: la lista non deve ridisegnarsi tutta quando cambia un
    /// preferito. Scansione e preferiti arrivano tramite onReceive.
    let catalog: AUPluginCatalog
    var allowNone: Bool = false

    let onSelect: (FXSelectionChoice) -> Void
    /// Chiude la finestra. La vista vive in un IsolatedHost (NSHostingView
    /// separato) per non ricalcolarsi a ogni aggiornamento del mixer, quindi
    /// presentationMode non arriva fin qui: la chiusura la fa il chiamante.
    let onClose: () -> Void

    private enum Tab: Hashable {
        case all
        case favorites
    }

    @State private var tab: Tab = AUPluginCatalog.shared.favoriteKeys.isEmpty ? .all : .favorites
    @State private var searchText = ""
    @State private var selectedCategory = "All"
    @State private var isScanning = false

    @State private var entries: [FXCatalogEntry] = []
    @State private var filteredEntries: [FXCatalogEntry] = []

    private let categories = [
        "All",
        "Reverb",
        "Delay",
        "Dynamics",
        "Distortion",
        "Modulation",
        "Other"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("SELECT FX · \(slotTitle)")
                    .font(.system(size: 16, weight: .bold))

                Spacer()

                Button("Cancel") {
                    onClose()
                }
            }

            Picker(
                "",
                selection: Binding(
                    get: { tab },
                    set: {
                        tab = $0
                        applyFilter()
                    }
                )
            ) {
                Text("Tutti").tag(Tab.all)
                Text("★ Preferiti").tag(Tab.favorites)
            }
            .pickerStyle(SegmentedPickerStyle())
            .labelsHidden()
            .frame(width: 260)

            HStack {
                Text("⌕")
                    .foregroundColor(.secondary)

                TextField(
                    "Search by name or manufacturer...",
                    text: Binding(
                        get: { searchText },
                        set: {
                            searchText = $0
                            applyFilter()
                        }
                    )
                )
            }
            .padding(8)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(6)

            HStack {
                Text("Category")
                    .font(.system(size: 11, weight: .semibold))

                Picker(
                    "Category",
                    selection: Binding(
                        get: { selectedCategory },
                        set: {
                            selectedCategory = $0
                            applyFilter()
                        }
                    )
                ) {
                    ForEach(categories, id: \.self) { category in
                        Text(category).tag(category)
                    }
                }
                .frame(width: 160)

                Spacer()

                Text("\(filteredEntries.count) effects")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Divider()

            if isScanning && entries.count <= AuxEffectType.allCases.count + 1 {
                Spacer()
                Text("Scanning Audio Units...")
                    .foregroundColor(.secondary)
                Spacer()

            } else if filteredEntries.isEmpty {
                Spacer()
                Text(emptyMessage)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer()

            } else {
                List(filteredEntries) { entry in
                    FXPluginRow(
                        entry: entry,
                        catalog: self.catalog,
                        onSelect: {
                            self.onSelect(entry.choice)
                            self.onClose()
                        }
                    )
                }
                .listStyle(PlainListStyle())
            }

            Divider()

            HStack {
                Button("Refresh Catalog") {
                    catalog.refresh()
                }
                .disabled(isScanning)

                Spacer()

                Button("Close") {
                    onClose()
                }
            }
        }
        .padding(20)
        // @Published invia subito il valore attuale: basta questo, senza
        // un ulteriore rebuild in onAppear.
        .onReceive(catalog.$components) { components in
            rebuildEntries(components)
        }
        .onReceive(catalog.$isScanning) { scanning in
            isScanning = scanning
        }
        .onReceive(catalog.$favoriteKeys) { _ in
            // Solo la scheda Preferiti dipende dall'elenco dei preferiti.
            // @Published notifica in willSet: rifiltra al giro successivo.
            guard tab == .favorites else { return }
            DispatchQueue.main.async {
                applyFilter()
            }
        }
    }

    private var emptyMessage: String {
        if tab == .favorites && catalog.favoriteKeys.isEmpty {
            return "Nessun preferito: nella scheda Tutti clicca ☆ accanto a un effetto"
        }
        return "No matching effects found"
    }

    // MARK: - Data preparation

    private func rebuildEntries(_ components: [AVAudioUnitComponent]) {
        var noneEntries: [FXCatalogEntry] = []
        if allowNone {
            noneEntries = [
                FXCatalogEntry(
                    id: "none|bypass",
                    choice: .none,
                    name: "Nessun effetto (Bypass)",
                    manufacturer: "Rimuovi plugin / Bypass diretto",
                    searchIndex: "nessun effetto bypass rimuovi vuoto clear none",
                    category: "All",
                    isBuiltIn: true,
                    favoriteKey: nil
                )
            ]
        }

        let builtInEntries: [FXCatalogEntry] = AuxEffectType.allCases.map { type in
            let category = type.rawValue
            return FXCatalogEntry(
                id: "builtin|\(type.rawValue)",
                choice: .builtIn(type),
                name: type.defaultDisplayName,
                manufacturer: "Built-in (Apple AU)",
                searchIndex: "\(type.defaultDisplayName) built-in apple \(category)".lowercased(),
                category: category,
                isBuiltIn: true,
                favoriteKey: AUPluginCatalog.favoriteKey(forBuiltIn: type.rawValue)
            )
        }

        let pluginEntries: [FXCatalogEntry] = components.map { component in
            let name = component.name
            let manufacturer = component.manufacturerName
            let pluginCategory = AUPluginPickerModal.category(forName: name)

            return FXCatalogEntry(
                id: "\(manufacturer)|\(name)|\(component.audioComponentDescription.componentSubType)",
                choice: .audioUnit(component),
                name: name,
                manufacturer: manufacturer,
                searchIndex: (name + " " + manufacturer).lowercased(),
                category: pluginCategory,
                isBuiltIn: false,
                favoriteKey: AUPluginCatalog.favoriteKey(for: component)
            )
        }

        entries = noneEntries + builtInEntries + pluginEntries
        applyFilter()
    }

    // MARK: - Filtering

    private func applyFilter() {
        let query = searchText.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).lowercased()

        let onlyFavorites = tab == .favorites
        let favorites = catalog.favoriteKeys

        filteredEntries = entries.filter { entry in
            if onlyFavorites {
                // Il Bypass (senza chiave) resta disponibile anche qui.
                if let key = entry.favoriteKey, !favorites.contains(key) {
                    return false
                }
            }

            let matchesSearch =
                query.isEmpty || entry.searchIndex.contains(query)

            let matchesCategory =
                selectedCategory == "All" ||
                entry.category == selectedCategory

            return matchesSearch && matchesCategory
        }
    }

    // MARK: - Category detection

    private static func category(forName rawName: String) -> String {
        let name = rawName.lowercased()

        if name.contains("reverb") || name.contains("space designer") {
            return "Reverb"
        }

        if name.contains("delay") || name.contains("echo") {
            return "Delay"
        }

        if name.contains("compressor") ||
            name.contains("limiter") ||
            name.contains("gate") ||
            name.contains("expander") {
            return "Dynamics"
        }

        if name.contains("distortion") ||
            name.contains("overdrive") ||
            name.contains("saturat") ||
            name.contains("bitcrusher") {
            return "Distortion"
        }

        if name.contains("chorus") ||
            name.contains("flanger") ||
            name.contains("phaser") ||
            name.contains("tremolo") ||
            name.contains("vibrato") {
            return "Modulation"
        }

        return "Other"
    }
}

// MARK: - Plugin Row

/// Riga leggera ad altezza fissa: la List (NSTableView) non deve misurare
/// ogni riga e scorre più fluida su macOS 10.15.
private struct FXPluginRow: View {
    let entry: FXCatalogEntry
    let catalog: AUPluginCatalog
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if entry.favoriteKey != nil {
                FXFavoriteStar(key: entry.favoriteKey!, catalog: catalog)
            } else {
                Color.clear.frame(width: 20, height: 20)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(entry.isBuiltIn ? .orange : .primary)
                    .lineLimit(1)

                Text("\(entry.manufacturer) · \(entry.category)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button("Select", action: onSelect)
                .font(.system(size: 11, weight: .semibold))
        }
        .frame(height: 34)
    }
}

/// Stellina dei preferiti. È l'unica parte che osserva il catalogo, quindi
/// un clic ridisegna solo le stelline e non tutta la lista.
private struct FXFavoriteStar: View {
    let key: String
    @ObservedObject var catalog: AUPluginCatalog

    var body: some View {
        Button(action: {
            self.catalog.toggleFavorite(self.key)
        }) {
            Text(catalog.isFavorite(key) ? "★" : "☆")
                .font(.system(size: 15))
                .foregroundColor(catalog.isFavorite(key) ? .yellow : .secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

// MARK: - Left Track Loader & Stem Pack Playlist View

/// Contenitore NON osservato per i frame delle righe della playlist.
/// Prima i frame passavano da una PreferenceKey -> @State, che invalidava
/// la vista a ogni layout ("Bound preference ... tried to update multiple
/// times per frame") e innescava cicli di layout sul main thread.
/// I frame servono solo durante il drag, quindi basta scriverli qui senza
/// provocare re-render.
final class PlaylistRowFrameStore {
    var frames: [UUID: CGRect] = [:]

    func record(_ id: UUID, frame: CGRect) -> Color {
        if frames[id] != frame {
            frames[id] = frame
        }
        return Color.clear
    }
}

private struct PlaylistStemPackRow: View {
    let index: Int
    let totalCount: Int
    let packName: String
    let bpmText: String
    let hasSavedConfig: Bool
    let hasFrozenAudio: Bool
    let isHighlighted: Bool
    let isLoaded: Bool
    let isPackPlaying: Bool
    let isLoadingPack: Bool
    let packID: UUID
    let frameStore: PlaylistRowFrameStore
    let isDragging: Bool
    let dragTranslationY: CGFloat
    let showTopDropLine: Bool
    let showBottomDropLine: Bool
    let onSelect: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void

    private var rowBackgroundColor: Color {
        isHighlighted ? Color.blue.opacity(0.22) : Color.secondary.opacity(0.06)
    }

    private var titleFontWeight: Font.Weight {
        isHighlighted ? .bold : .regular
    }

    private var offsetY: CGFloat {
        isDragging ? dragTranslationY : 0.0
    }

    private var rowOpacity: Double {
        isDragging ? 0.88 : 1.0
    }

    private var rowZIndex: Double {
        isDragging ? 10.0 : 0.0
    }

    private var dragBorderColor: Color {
        isDragging ? Color.blue : Color.clear
    }

    var body: some View {
        rowContent
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(rowBackgroundColor)
            .cornerRadius(6)
            .background(framePreferenceReader)
            .overlay(dropIndicatorOverlay)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(dragBorderColor, lineWidth: 1.5)
            )
            .offset(y: offsetY)
            .opacity(rowOpacity)
            .zIndex(rowZIndex)
    }

    private var rowContent: some View {
        HStack(spacing: 5) {
            leftInteractiveArea
            reorderButtons
        }
    }

    private var leftInteractiveArea: some View {
        HStack(spacing: 5) {
            Text("≡")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Color.secondary.opacity(0.75))

            packInfoColumn
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .gesture(dragGesture)
    }

    private var packInfoColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(index + 1). \(packName)")
                .font(.system(size: 11, weight: titleFontWeight))
                .lineLimit(1)

            HStack(spacing: 5) {
                Text(bpmText)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary)

                if hasSavedConfig {
                    Text("CFG")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(Color.orange)
                }

                if hasFrozenAudio {
                    Text("FRZ")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(Color.blue)
                }

                statusLabel
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var statusLabel: some View {
        if isPackPlaying {
            Text("PLAY")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundColor(.green)
                .lineLimit(1)
        } else if isLoaded {
            Text(isLoadingPack ? "..." : "OK")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundColor(.blue)
                .lineLimit(1)
        } else {
            EmptyView()
        }
    }

    private var reorderButtons: some View {
        let canMoveUp: Bool = index > 0
        let canMoveDown: Bool = index + 1 < totalCount

        return VStack(spacing: 2) {
            Button(action: onMoveUp) {
                Text("▲")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundColor(canMoveUp ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 18, height: 13)
                    .background(Color.secondary.opacity(canMoveUp ? 0.16 : 0.06))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!canMoveUp)

            Button(action: onMoveDown) {
                Text("▼")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundColor(canMoveDown ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 18, height: 13)
                    .background(Color.secondary.opacity(canMoveDown ? 0.16 : 0.06))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!canMoveDown)
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                onDragChanged(value.translation.height)
            }
            .onEnded { value in
                onDragEnded(value.translation.height)
            }
    }

    private var framePreferenceReader: some View {
        GeometryReader { geo in
            self.frameStore.record(
                self.packID,
                frame: geo.frame(in: .named("PlaylistScrollSpace"))
            )
        }
    }

    private var dropIndicatorOverlay: some View {
        VStack(spacing: 0) {
            if showTopDropLine {
                Rectangle()
                    .fill(Color.blue)
                    .frame(height: 2)
            }
            Spacer(minLength: 0)
            if showBottomDropLine {
                Rectangle()
                    .fill(Color.blue)
                    .frame(height: 2)
            }
        }
    }
}

struct LeftTrackLoaderView: View {
    @ObservedObject var backend: LiveStemBackend

    @State private var rowFrameStore = PlaylistRowFrameStore()
    @State private var draggingPackID: UUID? = nil
    @State private var dragTranslationY: CGFloat = 0.0
    @State private var dropTargetIndex: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            playlistHeaderSection
            playlistListSection
            Divider()
            novationControlPadSection
        }
        .padding(8)
        .background(Color.secondary.opacity(0.05))
    }

    @ViewBuilder
    private var playlistHeaderSection: some View {
        Text("PLAYLIST STEM PACKS")
            .font(.system(size: 12, weight: .bold))

        Text("Attivo: \(backend.loadedPackName)")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(.blue)
            .lineLimit(1)

        Button(action: {
            backend.scanStemPacks()
        }) {
            Text("Riscansiona")
                .font(.system(size: 10.5, weight: .medium))
                .frame(maxWidth: .infinity)
        }
        .disabled(backend.isLoadingPack || backend.isFreezingPack)

        Button(action: {
            importStemPackFolder()
        }) {
            Text(backend.isImportingPack ? "Import in corso..." : "Importa stempack...")
                .font(.system(size: 10.5, weight: .medium))
                .frame(maxWidth: .infinity)
        }
        .disabled(backend.isLoadingPack || backend.isFreezingPack || backend.isImportingPack)

        StemSeparationView(separator: backend.stemSeparator)

        Button(action: {
            backend.saveCurrentPackConfigurationAndFreeze()
        }) {
            Text(
                backend.isFreezingPack
                    ? "Freezing..."
                    : (backend.operatingMode == .prepare ? "Salva + Freeze" : "Salva Config")
            )
            .font(.system(size: 10.5, weight: .medium))
            .frame(maxWidth: .infinity)
        }
        .disabled(backend.loadedPackURL == nil || backend.isLoadingPack || backend.isFreezingPack)

        HStack(spacing: 4) {
            Button(action: {
                backend.trimLoadedPackLeadingSilence()
            }) {
                Text(
                    backend.activePackTrimSeconds > 0
                        ? String(format: "Trim %.2fs", backend.activePackTrimSeconds)
                        : "Trim Inizio"
                )
                .font(.system(size: 10.5, weight: .medium))
                .frame(maxWidth: .infinity)
            }
            .disabled(backend.isLoadingPack || backend.isFreezingPack || !backend.hasAnyLoadedStem)

            if backend.activePackTrimSeconds > 0 {
                Button(action: {
                    backend.resetPackLeadingTrim()
                }) {
                    Text("Reset")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .disabled(backend.isLoadingPack || backend.isFreezingPack)
            }
        }

        if let saveMessage = backend.packSaveMessage {
            Text(saveMessage)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(backend.packSaveIsError ? .red : .green)
                .lineLimit(3)
        }
    }

    @ViewBuilder
    private var playlistListSection: some View {
        if backend.availablePacks.isEmpty {
            Text("Nessun pack in StemPacks/")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .padding(.vertical, 6)
            Spacer(minLength: 0)

        } else {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(
                        Array(backend.availablePacks.enumerated()),
                        id: \.element.id
                    ) { idx, pack in
                        playlistRow(index: idx, pack: pack)
                    }
                }
                .coordinateSpace(name: "PlaylistScrollSpace")
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func importStemPackFolder() {
        let panel = NSOpenPanel()
        panel.title = "Importa stempack: scegli una cartella con i file audio"
        panel.prompt = "Importa"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        backend.importFolderAsStemPack(from: url)
    }

    private func formattedPackBPM(_ bpm: Double) -> String {
        let safeBPM = bpm > 0 ? bpm : 120.0
        if abs(safeBPM - safeBPM.rounded()) < 0.005 {
            return "\(Int(safeBPM.rounded())) BPM"
        }
        return String(format: "%.1f BPM", safeBPM)
    }

    private func computeDropTargetIndex(
        forDraggingID id: UUID,
        from sourceIndex: Int,
        translationY: CGFloat
    ) -> Int {
        let rowFrames = rowFrameStore.frames
        guard let startFrame = rowFrames[id] else {
            return sourceIndex
        }
        let draggedMidY = startFrame.midY + translationY
        var targetIndex = 0
        for (idx, item) in backend.availablePacks.enumerated() {
            guard idx != sourceIndex, let frame = rowFrames[item.id] else {
                continue
            }
            if frame.midY < draggedMidY {
                targetIndex += 1
            }
        }
        return min(max(0, targetIndex), max(0, backend.availablePacks.count - 1))
    }

    private func playlistRow(
        index: Int,
        pack: StemPackItem
    ) -> some View {
        let isHighlighted: Bool = (index == backend.highlightedPackIndex)
        let isLoaded: Bool = (pack.folderURL == backend.loadedPackURL)
        let isPackPlaying: Bool = isLoaded && backend.isPlaying
        let displayedBPM: Double = isLoaded ? backend.activePackBPM : pack.metadata.bpm
        let isDragging: Bool = (draggingPackID == pack.id)
        let draggingSourceIndex: Int? = draggingPackID.flatMap { dragID in
            backend.availablePacks.firstIndex { $0.id == dragID }
        }
        let showTopDropLine: Bool = (
            dropTargetIndex == index &&
            draggingSourceIndex != nil &&
            draggingSourceIndex! > index
        )
        let showBottomDropLine: Bool = (
            dropTargetIndex == index &&
            draggingSourceIndex != nil &&
            draggingSourceIndex! < index
        )

        return PlaylistStemPackRow(
            index: index,
            totalCount: backend.availablePacks.count,
            packName: pack.metadata.packName,
            bpmText: formattedPackBPM(displayedBPM),
            hasSavedConfig: pack.metadata.hasSavedConfig,
            hasFrozenAudio: pack.hasFrozenAudio,
            isHighlighted: isHighlighted,
            isLoaded: isLoaded,
            isPackPlaying: isPackPlaying,
            isLoadingPack: backend.isLoadingPack,
            packID: pack.id,
            frameStore: rowFrameStore,
            isDragging: isDragging,
            dragTranslationY: dragTranslationY,
            showTopDropLine: showTopDropLine,
            showBottomDropLine: showBottomDropLine,
            onSelect: {
                backend.highlightedPackIndex = index
                backend.loadStemPack(at: index, autoPlay: false)
            },
            onMoveUp: {
                backend.movePackUp(at: index)
            },
            onMoveDown: {
                backend.movePackDown(at: index)
            },
            onDragChanged: { translationY in
                draggingPackID = pack.id
                dragTranslationY = translationY
                dropTargetIndex = computeDropTargetIndex(
                    forDraggingID: pack.id,
                    from: index,
                    translationY: translationY
                )
            },
            onDragEnded: { translationY in
                let finalTarget = computeDropTargetIndex(
                    forDraggingID: pack.id,
                    from: index,
                    translationY: translationY
                )
                draggingPackID = nil
                dragTranslationY = 0.0
                dropTargetIndex = nil
                if finalTarget != index {
                    backend.movePack(from: index, to: finalTarget)
                }
            }
        )
    }

    @ViewBuilder
    private var novationControlPadSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("TRASPORTO / NOVATION")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundColor(.secondary)

            HStack(spacing: 5) {
                transportButton(title: "▲ Prev", color: nil, vPad: 6, disabled: backend.availablePacks.isEmpty) {
                    backend.selectPreviousPack()
                }
                transportButton(title: "▼ Next", color: nil, vPad: 6, disabled: backend.availablePacks.isEmpty) {
                    backend.selectNextPack()
                }
            }

            HStack(spacing: 5) {
                transportButton(title: "◄ Inizio", color: nil, vPad: 8, disabled: false) {
                    backend.restartTrack()
                }
                transportButton(
                    title: backend.isPlaying ? "► PLAY" : "► PAUSA",
                    color: backend.isPlaying ? Color.green : Color.red,
                    vPad: 8,
                    disabled: false
                ) {
                    backend.togglePlayPause()
                }
            }

            SessionRecordView(recorder: backend.sessionRecorder) {
                self.backend.toggleSessionRecording()
            }

            Button(action: {
                backend.loadHighlightedPack(autoPlay: false)
            }) {
                Text(backend.isLoadingPack ? "Caricamento..." : "CARICA PACK")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        (backend.isLoadingPack || backend.availablePacks.isEmpty)
                            ? Color.secondary.opacity(0.35)
                            : Color.blue
                    )
                    .cornerRadius(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(backend.isLoadingPack || backend.availablePacks.isEmpty)

            Text("Solo: TAP BPM · Rec Arm: REC")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.orange)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.14))
                .cornerRadius(5)
        }
    }

    private func transportButton(
        title: String,
        color: Color?,
        vPad: CGFloat,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(color != nil ? Color.white : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, vPad)
                .background(color ?? Color.secondary.opacity(0.16))
                .cornerRadius(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(disabled)
    }
}

// MARK: - Lightweight Transparent Knob Input Overlay

#if os(macOS)

struct KnobInputOverlay: NSViewRepresentable {
    let range: ClosedRange<Double>
    var isDisabled: Bool = false
    let getValue: () -> Double
    let setValue: (Double) -> Void
    let onReset: () -> Void

    func makeNSView(context: Context) -> KnobInputNSView {
        let view = KnobInputNSView()
        updateHandlers(on: view)
        return view
    }

    func updateNSView(
        _ nsView: KnobInputNSView,
        context: Context
    ) {
        updateHandlers(on: nsView)
    }

    private func updateHandlers(on view: KnobInputNSView) {
        view.range = range
        view.isDisabled = isDisabled
        view.getValue = getValue
        view.setValue = setValue
        view.onReset = onReset
    }
}

final class KnobInputNSView: NSView {
    var range: ClosedRange<Double> = 0...100
    var isDisabled: Bool = false
    var getValue: (() -> Double)?
    var setValue: ((Double) -> Void)?
    var onReset: (() -> Void)?

    private var dragStartY: CGFloat = 0
    private var dragStartValue: Double?

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return !isDisabled
    }

    override func mouseDown(with event: NSEvent) {
        guard !isDisabled else { return }

        if event.clickCount == 2 {
            dragStartValue = nil
            onReset?()
            return
        }

        dragStartY = event.locationInWindow.y
        dragStartValue = getValue?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDisabled, let startVal = dragStartValue else { return }

        let span = range.upperBound - range.lowerBound
        let sensitivity = span / 150.0
        let delta = Double(event.locationInWindow.y - dragStartY) * sensitivity
        let targetVal = max(
            range.lowerBound,
            min(range.upperBound, startVal + delta)
        )
        setValue?(targetVal)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartValue = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isDisabled else {
            super.scrollWheel(with: event)
            return
        }

        let delta = Double(event.deltaY)

        if abs(delta) > 0.01 {
            let current = getValue?() ?? range.lowerBound
            let span = range.upperBound - range.lowerBound
            let step = span / 50.0
            let newValue = max(
                range.lowerBound,
                min(range.upperBound, current + (delta > 0 ? step : -step))
            )
            setValue?(newValue)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

#endif

// MARK: - Isolated Hosting (layout SwiftUI confinato a un sotto-albero)

/// NSHostingView che accetta il primo click anche se la finestra/vista non
/// e' attiva, e diventa first responder senza "consumare" il click.
final class FirstClickHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }
}

/// NSView contenitore senza dimensione intrinseca che ospita un NSHostingView.
/// Il SwiftUI esterno lo vede come una foglia flessibile, quindi non entra
/// nel sotto-albero per misurarlo; il sotto-albero ha il suo grafo e
/// ricalcola il layout da solo quando cambia.
final class IsolatedHostContainerView: NSView {
    let host: FirstClickHostingView

    init(rootView: AnyView) {
        host = FirstClickHostingView(rootView: rootView)
        super.init(frame: .zero)
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) non supportato")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    override func layout() {
        super.layout()
        if host.frame != bounds {
            host.frame = bounds
        }
    }
}

/// Il contenuto viene costruito UNA volta (makeNSView). Le radici delle strip
/// osservano da sole backend/canale, quindi updateNSView non fa nulla: se
/// riassegnassimo rootView a ogni aggiornamento del SwiftUI esterno, su
/// macOS 10.15 i Button perderebbero il click in corso.
struct IsolatedHost<ID: Hashable>: NSViewRepresentable {
    let id: ID
    let makeContent: () -> AnyView

    init(id: ID, _ makeContent: @escaping () -> AnyView) {
        self.id = id
        self.makeContent = makeContent
    }

    func makeNSView(context: Context) -> IsolatedHostContainerView {
        IsolatedHostContainerView(rootView: makeContent())
    }

    func updateNSView(_ nsView: IsolatedHostContainerView, context: Context) {
    }
}

extension SettingsModalView {
    /// Riga di Settings per il default di un AUX: nome attuale + scelta
    /// plugin, copia dall'AUX caricato ora, o effetto di fabbrica.
    func defaultAuxRow(
        title: String,
        chosenName: String?,
        factoryName: String,
        target: LiveStemBackend.DefaultPadFXTarget
    ) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                Text(chosenName ?? "\(factoryName) (di fabbrica)")
                    .font(.system(size: 10))
                    .foregroundColor(chosenName == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
            }
            .frame(width: 170, alignment: .leading)

            Button("Scegli...") {
                self.presentationMode.wrappedValue.dismiss()
                self.onPickDefaultPadFX(target)
            }

            Button(target == .aux1 ? "Copia da AUX 1" : "Copia da AUX 2") {
                self.backend.setDefaultAuxFXFromCurrent(target)
            }

            Button("Ripristina") {
                self.backend.clearDefaultPadFX(for: target)
            }
            .disabled(chosenName == nil)
        }
    }

    /// Riga di Settings per un Default Pad FX: nome attuale + scelta plugin,
    /// copia dal PAD FX caricato ora sul canale, o nessun effetto.
    func defaultPadRow(
        title: String,
        currentName: String?,
        target: LiveStemBackend.DefaultPadFXTarget
    ) -> some View {
        let sourceChannel: Int
        switch target {
        case .allStems: sourceChannel = 0
        case .channel(let i): sourceChannel = i
        case .aux1, .aux2: sourceChannel = 0 // gli AUX usano defaultAuxRow
        }
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                Text(currentName ?? "Nessun effetto")
                    .font(.system(size: 10))
                    .foregroundColor(currentName == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
            }
            .frame(width: 170, alignment: .leading)

            Button("Scegli...") {
                self.presentationMode.wrappedValue.dismiss()
                self.onPickDefaultPadFX(target)
            }

            Button("Copia da CH\(sourceChannel + 1)") {
                self.backend.setDefaultPadFXFromChannel(sourceChannel, for: target)
            }

            Button("Nessuno") {
                self.backend.clearDefaultPadFX(for: target)
            }
            .disabled(currentName == nil)
        }
    }
}
