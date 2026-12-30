import SwiftUI
import AppKit
import AVFoundation

struct ContentView: View {
    @ObservedObject var backend: LiveStemBackend

    @State private var selection = ChannelSelection()
    /// In Live-Set l'EQ e' nascosto; il pulsante EQ apre il pannello del canale.
    @State private var showsLiveEQ: Bool = false

    private var isLive: Bool {
        backend.operatingMode == .liveSet
    }

    var body: some View {
        VStack(spacing: 0) {
            if isLive {
                StageHeaderView(backend: backend, showsEQ: $showsLiveEQ)
                    .frame(height: 108)
                if !showsLiveEQ {
                    StageSetlistView(backend: backend)
                        .padding(.horizontal, 12)
                }
            } else {
                HeaderView(backend: backend)
                    .frame(height: 52)
                Rectangle()
                    .fill(Theme.line)
                    .frame(height: 1)
            }

            HStack(spacing: 0) {
                if !isLive {
                    LeftTrackLoaderView(backend: backend)
                        .frame(width: 172)
                    Rectangle()
                        .fill(Theme.line)
                        .frame(width: 1)
                }

                MixerStripsView(
                    backend: backend,
                    selection: selection,
                    layout: isLive && !showsLiveEQ ? .stage : .panel
                )
                .padding(isLive ? 12 : 8)
            }
        }
        .frame(minWidth: 1240, minHeight: 700)
        .background(Theme.background)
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

                        Text("Effetti caricati all'avvio. Il primo stempack può caricare i suoi AUX; ai cambi successivi restano quelli in uso.")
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

                    Divider()

                    faderCurveSection

                    Divider()

                    launchControlSection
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

    /// Curva dei fader di canale: vale nell'app e sul Launch Control.
    private var faderCurveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Curva dei fader")
                .font(.system(size: 12, weight: .bold))

            Text("Graduale: sfumature regolari, a metà corsa -12 dB. Rapida: il suono entra appena alzi, a metà corsa -2,5 dB.")
                .font(.system(size: 10))
                .foregroundColor(Color.secondary)
                .lineLimit(2)

            Picker("", selection: $backend.faderCurve) {
                ForEach(FaderCurve.allCases, id: \.self) { curve in
                    Text(curve.displayName).tag(curve)
                }
            }
            .pickerStyle(SegmentedPickerStyle())
            .labelsHidden()
            .frame(width: 200)
        }
    }

    /// Template del Launch Control XL a cui mandare i colori dei LED.
    /// Deve essere lo stesso selezionato sul controller.
    private var launchControlSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Launch Control XL")
                .font(.system(size: 12, weight: .bold))

            Text("Template a cui mandare i colori dei LED: lo stesso selezionato sul controller.")
                .font(.system(size: 10))
                .foregroundColor(Color.secondary)
                .lineLimit(2)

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
            .frame(width: 120)

            Text("Sul controller: Solo = tap BPM, Record Arm = REC.")
                .font(.system(size: 10))
                .foregroundColor(Color.secondary)
        }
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
    let packName: String
    let bpmText: String
    let hasSavedConfig: Bool
    let hasFrozenAudio: Bool
    let isHighlighted: Bool
    let isLoaded: Bool
    let isPackPlaying: Bool
    let needsFreeze: Bool
    let isLoadingPack: Bool
    let packID: UUID
    let frameStore: PlaylistRowFrameStore
    let isDragging: Bool
    let dragTranslationY: CGFloat
    let showTopDropLine: Bool
    let showBottomDropLine: Bool
    let onSelect: () -> Void
    let onRemove: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void

    private var rowBackgroundColor: Color {
        isHighlighted ? Theme.blueFill : Color.clear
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
        isDragging ? Theme.blue : Color.clear
    }

    var body: some View {
        rowContent
            // Sopra rowContent, fuori dai suoi gesti di tocco e trascinamento.
            .overlay(removeButton, alignment: .topTrailing)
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

    private var removeButton: some View {
        Button(action: onRemove) {
            Text("✕")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(Theme.dim)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibility(label: Text("Togli \(packName) dalla scaletta"))
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 7) {
            Text("\(index + 1)")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .frame(width: 14, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(packName)
                    .font(.system(size: 12, weight: isLoaded ? .bold : .medium))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .padding(.trailing, 18)

                Text("\(bpmText), \(stateText)")
                    .font(.system(size: 10.5))
                    .foregroundColor(stateColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .gesture(dragGesture)
    }

    private var stateText: String {
        if isLoaded && isLoadingPack { return "carico" }
        if isPackPlaying { return "in play" }
        if needsFreeze { return "da freezare" }
        if hasFrozenAudio { return "freezato" }
        return hasSavedConfig ? "salvato" : "nuovo"
    }

    private var stateColor: Color {
        if isPackPlaying { return Theme.green }
        return needsFreeze ? Theme.amber : Theme.dim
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
                    .fill(Theme.blue)
                    .frame(height: 2)
            }
            Spacer(minLength: 0)
            if showBottomDropLine {
                Rectangle()
                    .fill(Theme.blue)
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
    @State private var isPackPickerPresented = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            playlistListSection
            StemSeparationView(separator: backend.stemSeparator)
            actionsSection
        }
        .padding(8)
        .sheet(isPresented: $isPackPickerPresented) {
            SetlistPackPickerView(backend: self.backend)
        }
    }

    private var isBusy: Bool {
        backend.isLoadingPack || backend.isFreezingPack
    }

    private var header: some View {
        HStack(spacing: 4) {
            SetlistMenu(backend: backend)
            // Menu di SwiftUI esiste solo da macOS 11: qui MenuButton.
            MenuButton(label: Text("+ Brano").font(.system(size: 11, weight: .semibold))) {
                Button(action: { self.afterMenuCloses { self.isPackPickerPresented = true } }) {
                    Text("Scegli dagli stempack...")
                }
                .disabled(backend.availablePacks.isEmpty)

                Button(action: { self.afterMenuCloses(self.importStemPackFolder) }) {
                    Text("Importa stempack...")
                }
                .disabled(isBusy || backend.isImportingPack)

                Button(action: {
                    self.afterMenuCloses { StemSeparationPicker.pickSong(for: self.backend.stemSeparator) }
                }) {
                    Text("Separa in stem...")
                }

                Button(action: { self.backend.scanStemPacks() }) {
                    Text("Riscansiona la cartella")
                }
                .disabled(isBusy)
            }
            .menuButtonStyle(BorderlessButtonMenuButtonStyle())
            .frame(width: 74, height: 24)
            .background(Theme.control)
            .cornerRadius(6)
        }
    }

    /// I pannelli modali si aprono al giro successivo, a menu gia' chiuso.
    private func afterMenuCloses(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if backend.isImportingPack {
                Text("Import in corso...")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.dim)
            }

            if backend.packSaveMessage != nil {
                Text(backend.packSaveMessage ?? "")
                    .font(.system(size: 10.5))
                    .foregroundColor(backend.packSaveIsError ? Theme.red : Theme.green)
                    .lineLimit(3)
            }

            HStack(spacing: 6) {
                FlatButton(
                    title: backend.activePackTrimSeconds > 0
                        ? String(format: "Trim %.2fs", backend.activePackTrimSeconds)
                        : "Trim inizio",
                    horizontalPadding: 4,
                    fontSize: 11,
                    expands: true,
                    isDisabled: isBusy || !backend.hasAnyLoadedStem
                ) {
                    self.backend.trimLoadedPackLeadingSilence()
                }

                if backend.activePackTrimSeconds > 0 {
                    FlatButton(title: "Annulla", horizontalPadding: 4, fontSize: 11, expands: true, isDisabled: isBusy) {
                        self.backend.resetPackLeadingTrim()
                    }
                } else {
                    FlatButton(
                        title: backend.isLoadingPack ? "Carico..." : "Carica",
                        horizontalPadding: 4,
                        fontSize: 11,
                        expands: true,
                        isDisabled: backend.isLoadingPack || backend.setlistPacks.isEmpty
                    ) {
                        self.backend.loadHighlightedPack(autoPlay: false)
                    }
                }
            }

            FlatButton(
                title: backend.isFreezingPack ? "Freeze in corso..." : "Salva + Freeze",
                height: 32,
                fill: Theme.amber,
                textColor: Theme.onAmber,
                expands: true,
                isDisabled: backend.loadedPackURL == nil || isBusy
            ) {
                self.backend.saveCurrentPackConfigurationAndFreeze()
            }
        }
    }

    @ViewBuilder
    private var playlistListSection: some View {
        if backend.setlistPacks.isEmpty {
            Text(backend.availablePacks.isEmpty
                ? "Nessun pack in StemPacks/"
                : "Scaletta vuota: aggiungi i brani da \"+ Brano\".")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)
                .padding(.vertical, 6)
            Spacer(minLength: 0)

        } else {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(
                        Array(backend.setlistPacks.enumerated()),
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
        for (idx, item) in backend.setlistPacks.enumerated() {
            guard idx != sourceIndex, let frame = rowFrames[item.id] else {
                continue
            }
            if frame.midY < draggedMidY {
                targetIndex += 1
            }
        }
        return min(max(0, targetIndex), max(0, backend.setlistPacks.count - 1))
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
            backend.setlistPacks.firstIndex { $0.id == dragID }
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
            packName: pack.metadata.packName,
            bpmText: formattedPackBPM(displayedBPM),
            hasSavedConfig: pack.metadata.hasSavedConfig,
            hasFrozenAudio: pack.hasFrozenAudio,
            isHighlighted: isHighlighted,
            isLoaded: isLoaded,
            isPackPlaying: isPackPlaying,
            needsFreeze: isLoaded && backend.hasUnfrozenPrepareChanges,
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
            onRemove: {
                backend.removePackFromSetlist(named: pack.folderName)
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
