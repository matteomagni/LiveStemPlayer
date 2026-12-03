import SwiftUI
import AppKit
import AVFoundation

struct ContentView: View {
    @ObservedObject var backend: LiveStemBackend

    var body: some View {
        HStack(spacing: 0) {
            LeftTrackLoaderView(backend: backend)
                .frame(width: 260)

            Divider()

            VStack(spacing: 0) {
                HeaderView(backend: backend)
                    .padding(16)

                Divider()

                ChannelsScrollView(backend: backend)
                    .padding(16)
            }

            Divider()

            FXRackView(backend: backend)
                .frame(width: 190)
        }
        .frame(minWidth: 1240, minHeight: 820)
    }
}

// MARK: - Header View

struct HeaderView: View {
    @ObservedObject var backend: LiveStemBackend
    @State private var bpmInputText: String = "120"
    @State private var isSettingsPresented: Bool = false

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

    private var barDurationText: String {
        let secondsPerBar = 240.0 / max(20.0, backend.activePackBPM)
        return String(format: "4/4 = %.2fs", secondsPerBar)
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("MACOS 8-CHANNEL STEM MIXER")
                .font(.system(size: 16, weight: .bold))

            Spacer()

            bpmControlSection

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
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsModalView(backend: self.backend)
                .frame(width: 540, height: 270)
        }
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

            Text(barDurationText)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(Color.secondary)
                .padding(.leading, 2)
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

            Spacer()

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

// MARK: - FX Rack View

private enum PluginPickerTarget {
    case aux2
    case aux1
    case master

    var title: String {
        switch self {
        case .aux2:
            return "AUX 2"
        case .aux1:
            return "AUX 1"
        case .master:
            return "MASTER FX"
        }
    }
}

enum FXSelectionChoice {
    case none
    case builtIn(AuxEffectType)
    case audioUnit(AVAudioUnitComponent)
}

struct FXRackView: View {
    @ObservedObject var backend: LiveStemBackend
    @ObservedObject var catalog: AUPluginCatalog = .shared

    @State private var isPluginPickerPresented = false
    @State private var pickerTarget: PluginPickerTarget = .aux1

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("FX RACK")
                .font(.system(size: 14, weight: .bold))

            Divider()

            effectSlot(
                title: "AUX 2",
                subtitle: "Return CH8",
                defaultEffectName: backend.aux2EffectType.defaultDisplayName,
                pluginName: backend.aux2PluginName,
                pluginError: backend.aux2PluginError,
                isDefaultColorSecondary: false,
                isGUIDisabled: false,
                onChoosePlugin: {
                    openPluginPicker(for: .aux2)
                },
                onOpenGUI: {
                    let forceGeneric = NSEvent.modifierFlags.contains(.option)
                    backend.openAux2GUI(forceGeneric: forceGeneric)
                }
            )

            Divider()

            effectSlot(
                title: "AUX 1",
                subtitle: "Return CH7",
                defaultEffectName: backend.aux1EffectType.defaultDisplayName,
                pluginName: backend.aux1PluginName,
                pluginError: backend.aux1PluginError,
                isDefaultColorSecondary: false,
                isGUIDisabled: false,
                onChoosePlugin: {
                    openPluginPicker(for: .aux1)
                },
                onOpenGUI: {
                    let forceGeneric = NSEvent.modifierFlags.contains(.option)
                    backend.openAux1GUI(forceGeneric: forceGeneric)
                }
            )

            Divider()

            effectSlot(
                title: "MASTER FX",
                subtitle: "Post Main Out",
                defaultEffectName: "Nessuno (Bypass)",
                pluginName: backend.masterPluginName,
                pluginError: backend.masterPluginError,
                isDefaultColorSecondary: true,
                isGUIDisabled: backend.masterPluginName == nil,
                onChoosePlugin: {
                    openPluginPicker(for: .master)
                },
                onOpenGUI: {
                    let forceGeneric = NSEvent.modifierFlags.contains(.option)
                    backend.openMasterGUI(forceGeneric: forceGeneric)
                }
            )

            Divider()

            masterOutputMetersSection

            Spacer()
        }
        .padding(14)
        .frame(maxHeight: .infinity)
        .background(Color.secondary.opacity(0.05))
        .onAppear {
            catalog.refresh()
        }
        .sheet(isPresented: $isPluginPickerPresented) {
            AUPluginPickerModal(
                slotTitle: pickerTarget.title,
                catalog: catalog,
                allowNone: pickerTarget == .master
            ) { choice in
                switch (pickerTarget, choice) {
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
            .frame(width: 620, height: 540)
        }
    }

    private var masterOutputMetersSection: some View {
        VStack(spacing: 8) {
            Text("MASTER OUT")
                .font(.system(size: 12, weight: .bold))
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 16) {
                VStack(spacing: 3) {
                    ChannelMeterView(meter: backend.masterLeftMeter)
                    Text("L")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary)
                }

                VStack(spacing: 3) {
                    ChannelMeterView(meter: backend.masterRightMeter)
                    Text("R")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func openPluginPicker(for target: PluginPickerTarget) {
        pickerTarget = target
        isPluginPickerPresented = true
    }

    private func effectSlot(
        title: String,
        subtitle: String,
        defaultEffectName: String,
        pluginName: String?,
        pluginError: String?,
        isDefaultColorSecondary: Bool,
        isGUIDisabled: Bool,
        onChoosePlugin: @escaping () -> Void,
        onOpenGUI: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .bold))

            Text(subtitle)
                .font(.system(size: 10))
                .foregroundColor(.secondary)

            if let pluginName = pluginName {
                Text(pluginName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.blue)
                    .lineLimit(2)
            } else {
                Text(defaultEffectName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isDefaultColorSecondary ? .secondary : .orange)
                    .lineLimit(2)
            }

            Button(action: onChoosePlugin) {
                HStack {
                    Text("+")
                    Text("Select FX / Plugin")
                }
                .font(.system(size: 10, weight: .medium))
                .frame(maxWidth: .infinity)
            }

            Button(action: onOpenGUI) {
                Text("Open GUI")
                    .font(.system(size: 10, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .disabled(isGUIDisabled)

            if let pluginError = pluginError {
                Text(pluginError)
                    .font(.system(size: 10))
                    .foregroundColor(.red)
                    .lineLimit(3)
            }
        }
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
}

// MARK: - AU Plugin Picker Modal

struct AUPluginPickerModal: View {
    let slotTitle: String
    @ObservedObject var catalog: AUPluginCatalog
    var allowNone: Bool = false

    let onSelect: (FXSelectionChoice) -> Void

    @Environment(\.presentationMode) var presentationMode

    @State private var searchText = ""
    @State private var selectedCategory = "All"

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
                    presentationMode.wrappedValue.dismiss()
                }
            }

            Divider()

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

            if catalog.isScanning && entries.count <= AuxEffectType.allCases.count {
                Spacer()
                Text("Scanning Audio Units...")
                    .foregroundColor(.secondary)
                Spacer()

            } else if filteredEntries.isEmpty {
                Spacer()
                Text("No matching effects found")
                    .foregroundColor(.secondary)
                Spacer()

            } else {
                List(filteredEntries) { entry in
                    pluginRow(entry)
                }
                .listStyle(PlainListStyle())
            }

            Divider()

            HStack {
                Button("Refresh Catalog") {
                    catalog.refresh()
                }
                .disabled(catalog.isScanning)

                Spacer()

                Button("Close") {
                    presentationMode.wrappedValue.dismiss()
                }
            }
        }
        .padding(20)
        .onAppear {
            rebuildEntries(catalog.components)
        }
        .onReceive(catalog.$components) { components in
            rebuildEntries(components)
        }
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
                    isBuiltIn: true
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
                isBuiltIn: true
            )
        }

        let pluginEntries: [FXCatalogEntry] = components.map { component in
            let pluginCategory = self.category(for: component)

            return FXCatalogEntry(
                id: "\(component.manufacturerName)|\(component.name)|\(component.audioComponentDescription.componentSubType)",
                choice: .audioUnit(component),
                name: component.name,
                manufacturer: component.manufacturerName,
                searchIndex: (
                    component.name + " " +
                    component.manufacturerName
                ).lowercased(),
                category: pluginCategory,
                isBuiltIn: false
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

        filteredEntries = entries.filter { entry in
            let matchesSearch =
                query.isEmpty || entry.searchIndex.contains(query)

            let matchesCategory =
                selectedCategory == "All" ||
                entry.category == selectedCategory

            return matchesSearch && matchesCategory
        }
    }

    // MARK: - Category detection

    private func category(for component: AVAudioUnitComponent) -> String {
        let name = component.name.lowercased()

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

    // MARK: - Plugin Row

    private func pluginRow(_ entry: FXCatalogEntry) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(entry.isBuiltIn ? .orange : .primary)

                HStack(spacing: 8) {
                    Text(entry.manufacturer)
                    Text("·")
                    Text(entry.category)
                }
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            }

            Spacer()

            Button("Select") {
                onSelect(entry.choice)
                presentationMode.wrappedValue.dismiss()
            }
            .font(.system(size: 11, weight: .semibold))
        }
        .padding(8)
    }
}

// MARK: - Left Track Loader & Stem Pack Playlist View

private struct PlaylistRowFramePreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct PlaylistStemPackRow: View {
    let index: Int
    let totalCount: Int
    let packName: String
    let bpmText: String
    let hasSavedConfig: Bool
    let isHighlighted: Bool
    let isLoaded: Bool
    let isPackPlaying: Bool
    let isLoadingPack: Bool
    let packID: UUID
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
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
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
        HStack(spacing: 6) {
            leftInteractiveArea
            reorderButtons
        }
    }

    private var leftInteractiveArea: some View {
        HStack(spacing: 6) {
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
                        .foregroundColor(.orange)
                }

                statusLabel
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var statusLabel: some View {
        if isPackPlaying {
            Text("In riproduzione")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.green)
                .lineLimit(1)
        } else if isLoaded {
            Text(isLoadingPack ? "Caricamento..." : "Caricato")
                .font(.system(size: 9, weight: .medium))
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
            Color.clear.preference(
                key: PlaylistRowFramePreferenceKey.self,
                value: [self.packID: geo.frame(in: .named("PlaylistScrollSpace"))]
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

    @State private var rowFrames: [UUID: CGRect] = [:]
    @State private var draggingPackID: UUID? = nil
    @State private var dragTranslationY: CGFloat = 0.0
    @State private var dropTargetIndex: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            playlistHeaderSection
            playlistListSection
            Divider()
            novationControlPadSection
        }
        .padding(14)
        .background(Color.secondary.opacity(0.05))
    }

    @ViewBuilder
    private var playlistHeaderSection: some View {
        Text("PLAYLIST STEM PACKS")
            .font(.system(size: 13, weight: .bold))

        Text("Attivo: \(backend.loadedPackName)")
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.blue)
            .lineLimit(1)

        HStack(spacing: 8) {
            Button("Riscansiona") {
                backend.scanStemPacks()
            }

            Button("Salva Config") {
                backend.saveCurrentPackConfiguration()
            }
            .disabled(backend.loadedPackURL == nil || backend.isLoadingPack)
        }

        HStack(spacing: 6) {
            Button(
                backend.activePackTrimSeconds > 0
                    ? String(format: "Trim Inizio (%.2fs)", backend.activePackTrimSeconds)
                    : "Trim Inizio"
            ) {
                backend.trimLoadedPackLeadingSilence()
            }
            .disabled(backend.isLoadingPack || !backend.hasAnyLoadedStem)

            if backend.activePackTrimSeconds > 0 {
                Button("Reset") {
                    backend.resetPackLeadingTrim()
                }
                .disabled(backend.isLoadingPack)
            }
        }

        if let saveMessage = backend.packSaveMessage {
            Text(saveMessage)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(backend.packSaveIsError ? .red : .green)
                .lineLimit(2)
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
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(
                        Array(backend.availablePacks.enumerated()),
                        id: \.element.id
                    ) { idx, pack in
                        playlistRow(index: idx, pack: pack)
                    }
                }
                .coordinateSpace(name: "PlaylistScrollSpace")
                .onPreferenceChange(PlaylistRowFramePreferenceKey.self) { frames in
                    self.rowFrames = frames
                }
            }
            .frame(maxHeight: .infinity)
        }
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
            isHighlighted: isHighlighted,
            isLoaded: isLoaded,
            isPackPlaying: isPackPlaying,
            isLoadingPack: backend.isLoadingPack,
            packID: pack.id,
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
        VStack(alignment: .leading, spacing: 8) {
            Text("CONTROLLI NOVATION")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.secondary)

            // Riga 1: Frecce Su / Giù (navigazione playlist)
            HStack(spacing: 8) {
                Button(action: {
                    backend.selectPreviousPack()
                }) {
                    HStack(spacing: 4) {
                        Text("▲")
                        Text("Prev")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.16))
                    .cornerRadius(6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(backend.availablePacks.isEmpty)

                Button(action: {
                    backend.selectNextPack()
                }) {
                    HStack(spacing: 4) {
                        Text("▼")
                        Text("Next")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.16))
                    .cornerRadius(6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(backend.availablePacks.isEmpty)
            }

            // Riga 2: Frecce < / > (Ricomincia da capo | Play/Pausa verde/rosso)
            HStack(spacing: 8) {
                Button(action: {
                    backend.restartTrack()
                }) {
                    HStack(spacing: 4) {
                        Text("◄")
                        Text("Inizio")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(Color.secondary.opacity(0.18))
                    .cornerRadius(6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())

                Button(action: {
                    backend.togglePlayPause()
                }) {
                    HStack(spacing: 4) {
                        Text("►")
                        Text(backend.isPlaying ? "PLAY" : "PAUSA")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(backend.isPlaying ? Color.green : Color.red)
                    .cornerRadius(6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
            }

            // Riga 3: Tasto Carica (Device - Note 105)
            Button(action: {
                backend.loadHighlightedPack(autoPlay: false)
            }) {
                Text(backend.isLoadingPack ? "Caricamento..." : "CARICA PACK (Device)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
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

            // 3 tasti extra sotto Device su Novation (Mute / Solo / Rec Arm)
            VStack(spacing: 4) {
                spareNovationSlot(label: "Mute (N106) · Libero")
                Text("Solo (N107) · TAP BPM")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.14))
                    .cornerRadius(5)
                spareNovationSlot(label: "Rec (N108) · Libero")
            }
        }
    }

    private func spareNovationSlot(label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(5)
    }
}

// MARK: - Channels Scroll View

struct ChannelsScrollView: View {
    @ObservedObject var backend: LiveStemBackend
    @ObservedObject var catalog: AUPluginCatalog = .shared

    @State private var isInsertPickerPresented = false
    @State private var insertPickerChannelIndex: Int = 0

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(spacing: 12) {
                ForEach(backend.channels) { channel in
                    ChannelStripContainerView(
                        channel: channel,
                        onLoadFile: channel.index < 6 ? {
                            pickAudioFile(for: channel.index)
                        } : nil,
                        onTrackShift: channel.index < 6 ? { deltaBeats in
                            backend.shiftChannel(at: channel.index, byBeats: deltaBeats)
                        } : nil,
                        onResetTrackShift: channel.index < 6 ? {
                            backend.resetChannelShift(at: channel.index)
                        } : nil,
                        onToggleLoop: channel.index < 6 ? {
                            backend.toggleChannelLoop(at: channel.index)
                        } : nil,
                        onChooseInsertFX: {
                            insertPickerChannelIndex = channel.index
                            isInsertPickerPresented = true
                        },
                        onOpenInsertGUI: {
                            let forceGeneric = NSEvent.modifierFlags.contains(.option)
                            backend.openChannelInsertGUI(
                                at: channel.index,
                                forceGeneric: forceGeneric
                            )
                        }
                    )
                }
            }
            .padding(.vertical, 4)
        }
        .sheet(isPresented: $isInsertPickerPresented) {
            AUPluginPickerModal(
                slotTitle: "CH \(insertPickerChannelIndex + 1) INSERT",
                catalog: catalog,
                allowNone: true
            ) { choice in
                switch choice {
                case .none:
                    backend.clearChannelInsert(at: insertPickerChannelIndex)

                case .builtIn(let type):
                    backend.setChannelInsertBuiltIn(at: insertPickerChannelIndex, type: type)

                case .audioUnit(let component):
                    backend.setChannelInsertPlugin(at: insertPickerChannelIndex, component: component)
                }
            }
            .frame(width: 620, height: 540)
        }
    }

    private func pickAudioFile(for channelIndex: Int) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        backend.loadSingleChannelFile(at: channelIndex, url: url)
    }
}

// MARK: - Channel Strip Container View

struct ChannelStripContainerView: View {
    @ObservedObject var channel: AudioChannelStrip
    let onLoadFile: (() -> Void)?
    let onTrackShift: ((Int) -> Void)?
    let onResetTrackShift: (() -> Void)?
    let onToggleLoop: (() -> Void)?
    let onChooseInsertFX: () -> Void
    let onOpenInsertGUI: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            channelHeader
            Divider()
            ChannelKnobsView(channel: channel)
            Divider()
            ChannelFaderView(channel: channel)
            Divider()
            if let onTrackShift = onTrackShift,
               let onResetTrackShift = onResetTrackShift {
                ChannelTrackShiftView(
                    shiftBeats: channel.trackShiftBeats,
                    isDisabled: channel.currentFile == nil,
                    onShift: onTrackShift,
                    onReset: onResetTrackShift
                )
            } else {
                VStack {
                    Text("AUX Return")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .frame(height: 67)
            }
            Divider()
            ChannelButtonsView(
                channel: channel,
                onToggleLoop: onToggleLoop,
                onChooseInsertFX: onChooseInsertFX,
                onOpenInsertGUI: onOpenInsertGUI
            )
        }
        .padding(8)
        .frame(width: 126, height: 736)
        .background(Color.secondary.opacity(0.06))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    Color.secondary.opacity(0.2),
                    lineWidth: 1.5
                )
        )
    }

    private var channelHeader: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text("CH \(channel.index + 1)")
                    .font(.system(size: 12, weight: .bold))

                Spacer(minLength: 2)

                if let onLoadFile = onLoadFile {
                    Button(action: onLoadFile) {
                        Text("+WAV")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.16))
                            .foregroundColor(.blue)
                            .cornerRadius(4)
                    }
                    .buttonStyle(PlainButtonStyle())
                } else {
                    Text("AUX")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }

            Text(channel.displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(
                    channel.index < 6 && channel.currentFile != nil
                        ? .primary
                        : .secondary
                )
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
        }
    }
}

// MARK: - Channel Knobs Section

struct ChannelKnobsView: View {
    @ObservedObject var channel: AudioChannelStrip

    var body: some View {
        VStack(spacing: 2) {
            KnobControlView(
                title: "Gain",
                value: $channel.gainValue,
                range: -12...12,
                defaultValue: 0.0
            )

            KnobControlView(
                title: "High",
                value: $channel.highValue,
                range: -12...12,
                defaultValue: 0.0
            )

            KnobControlView(
                title: "Mid",
                value: $channel.midValue,
                range: -12...12,
                defaultValue: 0.0
            )

            KnobControlView(
                title: "Low",
                value: $channel.lowValue,
                range: -12...12,
                defaultValue: 0.0
            )

            KnobControlView(
                title: channel.index == 7 ? "J37 Fbk" : "Aux2",
                value: $channel.aux2Value,
                range: 0...100,
                defaultValue: 0.0
            )

            KnobControlView(
                title: channel.index == 7 ? "J37 Time" : "Aux1",
                value: $channel.aux1Value,
                range: channel.index == 7 ? 0...1000 : 0...100,
                defaultValue: channel.index == 7 ? 254.0 : 0.0
            )

            KnobControlView(
                title: "Filter",
                value: $channel.filterValue,
                range: 0...100,
                defaultValue: 50.0
            )
        }
    }
}

// MARK: - Single Knob Control Component

struct KnobControlView: View {
    let title: String

    @Binding var value: Double

    let range: ClosedRange<Double>
    let defaultValue: Double

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 9, weight: .bold))

                Spacer()

                Text(String(format: "%.0f", value))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.blue)
            }
            .frame(width: 95)

            ZStack {
                Circle()
                    .stroke(
                        Color.secondary.opacity(0.3),
                        lineWidth: 3
                    )
                    .frame(width: 28, height: 28)

                Rectangle()
                    .fill(Color.blue)
                    .frame(width: 2, height: 8)
                    .offset(y: -6.5)
                    .rotationEffect(
                        .degrees(angleForValue(value))
                    )
            }
            .frame(width: 30, height: 30)
        }
        .padding(.vertical, 0.5)
        .contentShape(Rectangle())
        .overlay(
            KnobInputOverlay(
                range: range,
                getValue: { self.value },
                setValue: { self.value = $0 },
                onReset: { self.value = self.defaultValue }
            )
        )
    }

    private func angleForValue(_ val: Double) -> Double {
        let percentage =
            (val - range.lowerBound) /
            (range.upperBound - range.lowerBound)

        return -135.0 + (percentage * 270.0)
    }
}

// MARK: - Channel Fader & dB Meter Section

struct ChannelFaderView: View {
    @ObservedObject var channel: AudioChannelStrip
    private let sliderHeight: CGFloat = 98.0

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(spacing: 2) {
                Text("\(Int(channel.faderVolume * 100))%")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(height: 14)

                ZStack(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.3))
                        .frame(width: 6, height: sliderHeight)

                    Rectangle()
                        .fill(Color.blue)
                        .frame(width: 28, height: 14)
                        .cornerRadius(3)
                        .offset(y: -CGFloat(channel.faderVolume) * (sliderHeight - 14.0))
                }
                .frame(width: 36, height: sliderHeight)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let localY = max(
                                0,
                                min(sliderHeight, value.location.y)
                            )

                            let newNorm = 1.0 - Double(
                                localY / sliderHeight
                            )

                            channel.faderVolume = Float(newNorm)
                        }
                )
            }

            ChannelMeterView(meter: channel.meterModel, barHeight: 96.0)
        }
    }
}

struct ChannelMeterView: View {
    @ObservedObject var meter: ChannelMeterModel
    var barHeight: CGFloat = 128.0

    private let barWidth: CGFloat = 10.0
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
                .frame(width: 46, height: 15)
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

                VStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: barWidth, height: max(0, min(redSpan, fillHeight - (greenThreshold + yellowSpan))))
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: barWidth, height: max(0, min(yellowSpan, fillHeight - greenThreshold)))
                    Rectangle()
                        .fill(Color.green)
                        .frame(width: barWidth, height: max(0, min(greenThreshold, fillHeight)))
                }
                .cornerRadius(2)

                Rectangle()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: barWidth + 4, height: 1)
                    .offset(y: zeroDBOffset)
            }
            .frame(width: barWidth + 4, height: barHeight)
        }
    }
}

// MARK: - Channel Track Shift Section

struct ChannelTrackShiftView: View {
    let shiftBeats: Int
    let isDisabled: Bool
    let onShift: (Int) -> Void
    let onReset: () -> Void

    private var formattedShiftText: String {
        if shiftBeats > 0 {
            return "+\(shiftBeats)/4"
        } else if shiftBeats < 0 {
            return "\(shiftBeats)/4"
        }
        return "0"
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                Text("Shift")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.secondary)

                Spacer(minLength: 2)

                Text(formattedShiftText)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(shiftBeats == 0 ? .secondary : .orange)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        shiftBeats == 0
                            ? Color.secondary.opacity(0.12)
                            : Color.orange.opacity(0.18)
                    )
                    .cornerRadius(3)
            }
            .frame(height: 14)

            HStack(spacing: 2) {
                shiftButton(delta: -16, label: "-16")
                shiftButton(delta: -8, label: "-8")
                shiftButton(delta: -4, label: "-4")
                shiftButton(delta: -1, label: "-1")
            }

            HStack(spacing: 2) {
                shiftButton(delta: 1, label: "+1")
                shiftButton(delta: 4, label: "+4")
                shiftButton(delta: 8, label: "+8")
                shiftButton(delta: 16, label: "+16")
            }

            Button(action: onReset) {
                Text("Reset")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(shiftBeats == 0 ? Color.secondary : Color.orange)
                    .frame(maxWidth: .infinity)
                    .frame(height: 15)
                    .background(
                        shiftBeats == 0
                            ? Color.secondary.opacity(0.10)
                            : Color.orange.opacity(0.18)
                    )
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(shiftBeats == 0)
        }
        .frame(height: 67)
        .opacity(isDisabled ? 0.55 : 1.0)
    }

    private func shiftButton(delta: Int, label: String) -> some View {
        Button(action: {
            onShift(delta)
        }) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundColor(Color.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.16))
                .cornerRadius(3)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isDisabled)
    }
}

// MARK: - Channel Buttons Section

struct ChannelButtonsView: View {
    @ObservedObject var channel: AudioChannelStrip
    let onToggleLoop: (() -> Void)?
    let onChooseInsertFX: () -> Void
    let onOpenInsertGUI: () -> Void

    var body: some View {
        VStack(spacing: 3) {
            Button(channel.isMuted ? "mute" : "MUTE") {
                channel.isMuted.toggle()
            }
            .font(.system(size: 10, weight: .bold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .foregroundColor(
                !channel.isMuted ? Color.white : Color.primary
            )
            .background(
                !channel.isMuted
                    ? Color.green
                    : Color.secondary.opacity(0.15)
            )
            .cornerRadius(4)

            if let onToggleLoop = onToggleLoop {
                Button(action: onToggleLoop) {
                    Text(channel.isLooping ? "LOOP ON" : "loop")
                        .font(.system(size: 10, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .foregroundColor(
                            channel.isLooping ? Color.white : Color.primary
                        )
                        .background(
                            channel.isLooping
                                ? Color.purple
                                : Color.secondary.opacity(0.15)
                        )
                        .cornerRadius(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(channel.currentFile == nil)
                .opacity(channel.currentFile == nil ? 0.55 : 1.0)
            }

            Button(channel.isInsertActive ? "FX ON" : "fx off") {
                channel.isInsertActive.toggle()
            }
            .font(.system(size: 10, weight: .bold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .foregroundColor(
                channel.isInsertActive ? Color.white : Color.primary
            )
            .background(
                channel.isInsertActive
                    ? Color.orange
                    : Color.secondary.opacity(0.15)
            )
            .cornerRadius(4)

            Text(channel.insertPluginError ?? channel.insertPluginName ?? "Nessun FX")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(
                    channel.insertPluginError != nil
                        ? .red
                        : (channel.insertPluginName != nil ? .blue : .secondary)
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(height: 13)

            HStack(spacing: 4) {
                Button(action: onChooseInsertFX) {
                    Text("+FX")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }

                Button(action: onOpenInsertGUI) {
                    Text("GUI")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .disabled(channel.insertPluginName == nil)
            }
        }
    }
}

// MARK: - Lightweight Transparent Knob Input Overlay

#if os(macOS)

struct KnobInputOverlay: NSViewRepresentable {
    let range: ClosedRange<Double>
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
        view.getValue = getValue
        view.setValue = setValue
        view.onReset = onReset
    }
}

final class KnobInputNSView: NSView {
    var range: ClosedRange<Double> = 0...100
    var getValue: (() -> Double)?
    var setValue: ((Double) -> Void)?
    var onReset: (() -> Void)?

    private var dragStartY: CGFloat = 0
    private var dragStartValue: Double?

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            dragStartValue = nil
            onReset?()
            return
        }

        dragStartY = event.locationInWindow.y
        dragStartValue = getValue?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startVal = dragStartValue else { return }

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