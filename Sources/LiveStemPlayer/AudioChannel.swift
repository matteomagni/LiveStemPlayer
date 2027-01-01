import Foundation
import AVFoundation
import Accelerate
import SwiftUI
import Darwin

final class ChannelMeterModel: ObservableObject {
    @Published var levelDB: Float = -60.0
    @Published var peak2sDB: Float = -60.0
}

final class MeterPeakAccumulator {
    let model = ChannelMeterModel()
    private let pendingPeakBitsPtr: UnsafeMutablePointer<Int32>
    private var smoothedDB: Float = -60.0
    private var recentPeaks: [(time: CFAbsoluteTime, db: Float)] = []

    init() {
        pendingPeakBitsPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        pendingPeakBitsPtr.initialize(to: 0)
        recentPeaks.reserveCapacity(40)
    }

    deinit {
        pendingPeakBitsPtr.deinitialize(count: 1)
        pendingPeakBitsPtr.deallocate()
    }

    func recordAudioThreadPeak(_ peak: Float) {
        guard peak.isFinite && peak > 0.0 else { return }
        let clamped = min(peak, 100.0)
        let newBits = Int32(bitPattern: clamped.bitPattern)

        while true {
            let currentBits = OSAtomicAdd32Barrier(0, pendingPeakBitsPtr)
            let currentVal = Float(bitPattern: UInt32(bitPattern: currentBits))
            if clamped <= currentVal {
                return
            }
            if OSAtomicCompareAndSwap32Barrier(currentBits, newBits, pendingPeakBitsPtr) {
                return
            }
        }
    }

    func resetPending() {
        while true {
            let currentBits = OSAtomicAdd32Barrier(0, pendingPeakBitsPtr)
            if currentBits == 0 { return }
            if OSAtomicCompareAndSwap32Barrier(currentBits, 0, pendingPeakBitsPtr) {
                return
            }
        }
    }

    private func consumePendingPeakLinear() -> Float {
        while true {
            let currentBits = OSAtomicAdd32Barrier(0, pendingPeakBitsPtr)
            if currentBits == 0 {
                return 0.0
            }
            if OSAtomicCompareAndSwap32Barrier(currentBits, 0, pendingPeakBitsPtr) {
                return Float(bitPattern: UInt32(bitPattern: currentBits))
            }
        }
    }

    func updateSnapshot(now: CFAbsoluteTime) {
        let linear = consumePendingPeakLinear()
        let rawDB: Float = linear > 0.0001
            ? max(-60.0, min(12.0, 20.0 * log10f(linear)))
            : -60.0

        if rawDB >= smoothedDB {
            smoothedDB = rawDB
        } else {
            smoothedDB = max(rawDB, smoothedDB - 1.8)
            if smoothedDB < -59.5 && rawDB <= -59.5 {
                smoothedDB = -60.0
            }
        }

        if !recentPeaks.isEmpty {
            recentPeaks.removeAll { (now - $0.time) > 2.0 }
        }
        if rawDB > -59.5 {
            recentPeaks.append((time: now, db: rawDB))
        }

        var max2s: Float = -60.0
        for entry in recentPeaks {
            if entry.db > max2s {
                max2s = entry.db
            }
        }

        // Soglie larghe = meno publish SwiftUI (le barre possono essere
        // meno fluide, il main thread resta piu' libero).
        let levelChanged =
            abs(model.levelDB - smoothedDB) >= 0.5 ||
            (smoothedDB == -60.0 && model.levelDB != -60.0)
        // Il testo del picco cambia a passi di 0.5 dB: leggibile e con pochi publish.
        let quantizedPeak: Float = max2s <= -59.5 ? -60.0 : (max2s * 2.0).rounded() / 2.0
        let peakChanged = model.peak2sDB != quantizedPeak

        if levelChanged {
            model.levelDB = smoothedDB
        }
        if peakChanged {
            model.peak2sDB = quantizedPeak
        }
    }
}

class AudioChannelStrip: ObservableObject, Identifiable {
    let index: Int
    let roleName: String
    @Published var displayName: String

    let player = AVAudioPlayerNode()
    let eqNode = AVAudioUnitEQ(numberOfBands: 4)
    /// Solo CH7 (ritorno AUX1): Gain in ingresso alla strip, separato
    /// dall'EQ. Catena di CH7:
    /// send AUX1 -> Gain -> Mute -> Filtro -> FX1 -> EQ -> (PAD) -> Volume.
    let returnGainNode = AVAudioUnitEQ(numberOfBands: 1)

    /// true solo per CH7: l'effetto AUX1 sta dentro la strip (fra filtro ed EQ).
    /// CH8 resta col routing classico: FX2 -> EQ -> Mute -> PAD -> Volume -> Filtro.
    var hasAuxFXInStrip: Bool { index == 6 }

    // Pre-Insert FX seriale in alto (post-EQ, pre-MuteGate, incluso nel freeze)
    let preInsertInputAdapter = AVAudioMixerNode()
    let preInsertOutputAdapter = AVAudioMixerNode()
    var preInsertFXNode: AVAudioUnit?
    var preInsertInputFormat: AVAudioFormat?
    var preInsertOutputFormat: AVAudioFormat?
    @Published var preInsertPluginName: String?
    @Published var preInsertPluginError: String?
    var preInsertLoadRequestID = UUID()

    // Mandate indipendenti, Insert Pad FX seriale e fader post-mute
    let insertInputAdapter = AVAudioMixerNode()
    let insertOutputAdapter = AVAudioMixerNode()
    /// Percorso dry parallelo all'Insert Pad: ON/OFF del PAD e' un crossfade
    /// dry/wet fra questi due mixer, il plugin non viene mai bypassato.
    let insertDryAdapter = AVAudioMixerNode()
    var insertFXNode: AVAudioUnit?
    var insertInputFormat: AVAudioFormat?
    var insertOutputFormat: AVAudioFormat?
    @Published var insertPluginName: String?
    @Published var insertPluginError: String?
    var insertLoadRequestID = UUID()

    let faderMixerNode = AVAudioMixerNode() // Volume post-mute
    /// Filtro live DJ (Row 3 MIDI), dopo l'Insert Pad FX e il fader, prima di
    /// Main e AUX: filtra anche la coda del PAD. Band 0 = LPF/HPF risonante,
    /// globalGain = gate a filtro tutto chiuso (rampa, niente click).
    let filterNode = AVAudioUnitEQ(numberOfBands: 1)
    let aux1SendNode = AVAudioMixerNode()
    let aux2SendNode = AVAudioMixerNode()

    let muteGateMixer = AVAudioMixerNode()
    private let meterAccumulator = MeterPeakAccumulator()
    let meterModel: ChannelMeterModel
    private let tapGlitchTracker: AudioTapGlitchTracker

    private enum FilterLogMode: String {
        case bypass = "BYPASS"
        case lowPass = "LPF"
        case highPass = "HPF"
    }

    private var filterWindowStartTicks: UInt64 = 0
    private var filterBurstCount: Int = 0
    private var filterTotalExecMs: Double = 0.0
    private var filterMaxExecMs: Double = 0.0
    private var filterModeSwitchCount: Int = 0
    private var filterMuteToggleCount: Int = 0
    private var lastLoggedFilterMode: FilterLogMode = .bypass
    private var lastLoggedFilterClosed: Bool = false

    var currentFile: AVAudioFile?
    private var stereoBuffer: AVAudioPCMBuffer?
    private var loadedFileModificationDate: Date?
    private var loadedFileSize: UInt64?
    @Published private(set) var isLooping: Bool = false

    private var isMeterTapInstalled: Bool = false
    private(set) var meterTapPoint: MeterTapPoint = .post
    private var meterTapNode: AVAudioNode?
    private static let bufferReleaseQueue = DispatchQueue(
        label: "com.livestemplayer.bufferrelease",
        qos: .utility
    )

    // Posizione da ripristinare dopo una ricostruzione del routing o una pausa.
    private var pendingResumeFrame: AVAudioFramePosition?
    private var pausedFrame: AVAudioFramePosition?
    private var scheduledOffsetFrames: AVAudioFramePosition = 0
    private var plannedPlayHostTime: UInt64 = 0
    private var plannedPlayTimelineFrame: AVAudioFramePosition = 0
    private(set) var trimStartFrame: AVAudioFramePosition = 0
    @Published private(set) var trackShiftBeats: Int = 0
    private(set) var trackShiftBPM: Double = 120.0
    private let scheduleStateLock = NSLock()
    private var activeScheduleToken: UInt64 = 0
    private var playbackActiveFlag: Bool = false
    private var hasReachedPlaybackEnd: Bool = false
    private var isPreparedAtFrameZero: Bool = false

    var isPlaybackActive: Bool {
        scheduleStateLock.lock()
        let active = playbackActiveFlag
        scheduleStateLock.unlock()
        return active
    }

    var hasPausedPosition: Bool {
        pausedFrame != nil
    }

    var currentPausedFrame: AVAudioFramePosition? {
        pausedFrame
    }

    var loadedPCMBuffer: AVAudioPCMBuffer? {
        stereoBuffer
    }

    static let targetFormat = AVAudioFormat(
        standardFormatWithSampleRate: 44100.0,
        channels: 2
    )!

    private var isApplyingMIDIUpdate: Bool = false
    private var hasPendingUIPublish: Bool = false
    private var appliedFilterBypass: Bool = true
    private var appliedFilterType: AVAudioUnitEQFilterType? = nil
    private var appliedFilterBandwidth: Float = -1.0
    /// true = gate del filtro aperto (globalGain 0 dB), false = chiuso (-96 dB).
    private var appliedFilterGateOpen: Bool = true
    private var filterGateRampGeneration: UInt64 = 0
    private var appliedMuteGateVolume: Float = -1.0

    var onAux1ValueChanged: ((Double) -> Void)?
    var onAux2ValueChanged: ((Double) -> Void)?
    var onPlaybackReachedEnd: (() -> Void)?

    var faderVolume: Float = 1.0 {
        willSet {
            if !isApplyingMIDIUpdate {
                objectWillChange.send()
            } else {
                hasPendingUIPublish = true
            }
        }
        didSet {
            if !isFaderAudioAlreadyApplied {
                updateOutputVolume()
            }
        }
    }

    @Published var isMuted: Bool = false {
        didSet {
            updateMuteGateVolume()
        }
    }

    // PRE-INSERT FX seriale in alto (compressori/dinamiche, freezato in Live-Set)
    @Published var isPreInsertActive: Bool = true {
        didSet {
            applyBypassOffMain(preInsertFXNode, bypass: !isPreInsertActive, slot: "PRE")
            onPreInsertParamsChanged?()
        }
    }

    // INSERT FX seriale sul Pad in basso (post-mute, pre-fader e pre-AUX, NON freezato)
    // ON/OFF = crossfade dry/wet di ~25 ms. NON usa shouldBypassEffect: sui
    // plugin AUv2 (Waves ecc.) il cambio di bypass puo' bloccare il render
    // thread di tutto l'engine per 100-200 ms (audio fermo su tutti i canali).
    @Published var isInsertActive: Bool = false {
        didSet {
            guard oldValue != isInsertActive else { return }
            let generation = crossfadeInsert(toWet: isInsertActive)
            if usesHardInsertBypass {
                // Prepare: bypass vero per risparmiare CPU (qualche lag accettato).
                // ON: il plugin riparte subito, il crossfade fa entrare il wet.
                // OFF: bypass solo a crossfade finito, se nel frattempo nulla e' cambiato.
                applyBypassOffMain(
                    insertFXNode,
                    bypass: !isInsertActive,
                    slot: "PAD",
                    delayMilliseconds: isInsertActive ? 0 : 40,
                    onlyIfInsertFadeGeneration: isInsertActive ? nil : generation
                )
            }
            if meterTapPoint == .post, isMeterTapInstalled {
                removeMeterTap()
                installMeterTap()
            }
        }
    }

    /// true in Prepare: il PAD su OFF mette davvero il plugin in bypass (meno CPU).
    /// false in Live-Set: il plugin non va mai in bypass (shouldBypassEffect sui
    /// plugin Waves blocca il render di tutto l'engine), ON/OFF e' solo crossfade.
    var usesHardInsertBypass: Bool = true {
        didSet {
            guard oldValue != usesHardInsertBypass else { return }
            applyBypassOffMain(
                insertFXNode,
                bypass: usesHardInsertBypass && !isInsertActive,
                slot: "PAD"
            )
        }
    }

    @Published var isUsingFrozenAudio: Bool = false

    var onPreInsertParamsChanged: (() -> Void)?
    var onStudioEQParamsChanged: (() -> Void)?

    // Controlli EQ SSL 4000E (HF, HMF, LMF, LF + ON/OFF, sempre live)
    @Published var isEQEnabled: Bool = true {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var gainValue: Double = 0.0 {
        didSet {
            applyEQSettings()
            // Il Gain è incluso nel freeze: segnala modifiche non freezate in Prepare.
            onStudioEQParamsChanged?()
        }
    }

    /// Pan: -100 (sinistra) .. 0 (centro) .. +100 (destra). Non entra nel freeze:
    /// agisce dal vivo sia in Prepare sia in Live-Set.
    @Published var panValue: Double = 0.0 {
        didSet {
            applyPan()
            // Nessun nuovo render, ma va salvato nel pack: stesso avviso del Gain.
            onStudioEQParamsChanged?()
        }
    }

    // HF (Red): -15..+15 dB, 1.5..16 kHz, Shelf (default) o Bell
    @Published var hfGainDB: Double = 0.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var hfFreqHz: Double = 8000.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var isHFBell: Bool = false {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    // HMF (Green): -15..+15 dB, 0.6..7 kHz, Q 3.0..0.5
    @Published var hmfGainDB: Double = 0.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var hmfFreqHz: Double = 3000.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var hmfQ: Double = 1.5 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    // LMF (Blue): -15..+15 dB, 0.2..2.5 kHz, Q 3.0..0.5
    @Published var lmfGainDB: Double = 0.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var lmfFreqHz: Double = 1000.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var lmfQ: Double = 1.5 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    // LF (Brown): -15..+15 dB, 30..450 Hz, Shelf (default) o Bell
    @Published var lfGainDB: Double = 0.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var lfFreqHz: Double = 100.0 {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    @Published var isLFBell: Bool = false {
        didSet {
            applyEQSettings()
            onStudioEQParamsChanged?()
        }
    }

    // Mandate AUX indipendenti (0–100)
    // Su CH8 (index == 7) i knob controllano i parametri di AUX2 (J37 Time/Feedback).
    var aux1Value: Double = 0.0 {
        willSet {
            if !isApplyingMIDIUpdate {
                objectWillChange.send()
            } else {
                hasPendingUIPublish = true
            }
        }
        didSet {
            if index != 7 {
                if !isAuxAudioAlreadyApplied {
                    aux1SendNode.outputVolume = Float(
                        min(100.0, max(0.0, aux1Value)) / 100.0
                    )
                }
            } else {
                onAux1ValueChanged?(aux1Value)
            }
        }
    }

    var aux2Value: Double = 0.0 {
        willSet {
            if !isApplyingMIDIUpdate {
                objectWillChange.send()
            } else {
                hasPendingUIPublish = true
            }
        }
        didSet {
            if index != 7 {
                if !isAuxAudioAlreadyApplied {
                    aux2SendNode.outputVolume = Float(
                        min(100.0, max(0.0, aux2Value)) / 100.0
                    )
                }
            } else {
                onAux2ValueChanged?(aux2Value)
            }
        }
    }

    var filterValue: Double = 50.0 {
        willSet {
            if !isApplyingMIDIUpdate {
                objectWillChange.send()
            } else {
                hasPendingUIPublish = true
            }
        }
        didSet { applyFilter() }
    }

    @Published var eqSettings = ChannelEQSettings()

    init(index: Int, roleName: String) {
        self.index = index
        self.roleName = roleName
        self.displayName = roleName
        self.meterModel = meterAccumulator.model
        self.tapGlitchTracker = AudioTapGlitchTracker(label: "CH\(index + 1) POST-EQ")

        setupEQBands()
        syncAudioNodeVolumes()
    }

    deinit {
        removeMeterTap()
    }

    // MARK: - Fast MIDI Setters & Throttled UI Sync

    /// Aggiorna il modello del fader (UI/Live Set) dal main thread. Se il
    /// volume audio e' gia' stato applicato dal thread CoreMIDI
    /// (applyFaderAudioFromMIDIThread) non lo si riscrive: il valore del
    /// drain sul main thread puo' essere piu' vecchio di quello appena
    /// applicato e farebbe tornare indietro il fader per un attimo.
    func setFaderFromMIDI(_ value: Float, audioAlreadyApplied: Bool = false) {
        isApplyingMIDIUpdate = true
        isFaderAudioAlreadyApplied = audioAlreadyApplied
        faderVolume = value
        isFaderAudioAlreadyApplied = false
        isApplyingMIDIUpdate = false
    }

    // MARK: - Mandate AUX: volume applicato dal thread CoreMIDI

    private var isAuxAudioAlreadyApplied: Bool = false

    /// true se la mandata AUX di questo canale e' un semplice volume
    /// (CH1-7) e si puo' quindi applicare subito dal thread CoreMIDI.
    /// Su CH8 i knob AUX muovono parametri del J37: restano sul main thread.
    var canApplyAuxSendFromMIDIThread: Bool { index != 7 }

    /// Sicura da chiamare da qualsiasi thread (CoreMIDI incluso).
    /// `value` in 0-100 come aux1Value/aux2Value.
    func applyAuxSendAudioFromMIDIThread(aux: Int, value: Double) {
        guard canApplyAuxSendFromMIDIThread else { return }
        let volume = Float(min(100.0, max(0.0, value)) / 100.0)
        if aux == 1 {
            aux1SendNode.outputVolume = volume
        } else {
            aux2SendNode.outputVolume = volume
        }
    }

    // MARK: - Fader: risposta immediata senza click
    //
    // Prima il CC del fader passava dal main thread (drain MIDI) prima di
    // toccare l'audio: con la UI impegnata (meter, SwiftUI, caricamenti) il
    // cut arrivava in ritardo. Ora il volume del faderMixerNode si imposta
    // direttamente dal thread CoreMIDI; il main thread aggiorna solo la UI.
    //
    // Per i salti grandi (cut secchi 100% -> 0%) una micro-rampa di ~8 ms
    // evita il click (lo stesso problema risolto sul mute, ma molto piu'
    // corta: non si sente come ritardo). I movimenti normali, a piccoli passi,
    // vanno diretti. Un nuovo valore annulla la rampa in corso e riparte dal
    // volume attuale del nodo.

    private static let faderRampQueue = DispatchQueue(
        label: "com.livestemplayer.faderramp",
        qos: .userInteractive
    )
    /// Salto oltre il quale si usa la micro-rampa (in volume, dopo la curva).
    private static let faderJumpThreshold: Float = 0.15
    private static let faderRampSteps = 4
    private static let faderRampStepMicroseconds = 2_000 // 4 x 2 ms ~ 8 ms

    private let faderLock = NSLock()
    private var faderRampGeneration: UInt64 = 0
    private var isFaderAudioAlreadyApplied: Bool = false
    /// Letta anche dal thread CoreMIDI: sempre sotto faderLock.
    private var faderCurve: FaderCurve = .gradual

    /// Cambia la curva e riapplica subito il volume alla posizione attuale.
    func setFaderCurve(_ curve: FaderCurve) {
        faderLock.lock()
        let changed = faderCurve != curve
        faderCurve = curve
        faderLock.unlock()
        if changed { updateOutputVolume() }
    }

    private func faderGain(at position: Float) -> Float {
        faderLock.lock()
        defer { faderLock.unlock() }
        return faderCurve.gain(at: position)
    }

    /// Sicura da chiamare da qualsiasi thread (CoreMIDI incluso).
    func applyFaderAudioFromMIDIThread(_ value: Float) {
        setFaderNodeVolume(value, ramped: true)
    }

    @discardableResult
    private func bumpFaderRampGeneration() -> UInt64 {
        faderLock.lock()
        defer { faderLock.unlock() }
        faderRampGeneration &+= 1
        return faderRampGeneration
    }

    fileprivate func currentFaderRampGeneration() -> UInt64 {
        faderLock.lock()
        defer { faderLock.unlock() }
        return faderRampGeneration
    }

    /// `position` e' la posizione del fader (0-1); la curva la converte in volume.
    private func setFaderNodeVolume(_ position: Float, ramped: Bool) {
        let target = faderGain(at: position)
        let mixer = faderMixerNode
        let generation = bumpFaderRampGeneration()
        let start = min(1.0, max(0.0, mixer.outputVolume))

        guard ramped, abs(target - start) > Self.faderJumpThreshold else {
            mixer.outputVolume = target
            return
        }

        let steps = Self.faderRampSteps
        let box = FaderRampGenerationBox(owner: self)
        // Primo passo subito: la risposta parte senza attese.
        mixer.outputVolume = start + (target - start) / Float(steps)
        for step in 2...steps {
            let value = (step == steps)
                ? target
                : start + (target - start) * Float(step) / Float(steps)
            let delay = Self.faderRampStepMicroseconds * (step - 1)
            Self.faderRampQueue.asyncAfter(deadline: .now() + .microseconds(delay)) {
                guard box.currentGeneration() == generation else { return }
                mixer.outputVolume = value
            }
        }
    }

    func setAux1FromMIDI(_ value: Double, audioAlreadyApplied: Bool = false) {
        isApplyingMIDIUpdate = true
        isAuxAudioAlreadyApplied = audioAlreadyApplied
        aux1Value = value
        isAuxAudioAlreadyApplied = false
        isApplyingMIDIUpdate = false
    }

    func setAux2FromMIDI(_ value: Double, audioAlreadyApplied: Bool = false) {
        isApplyingMIDIUpdate = true
        isAuxAudioAlreadyApplied = audioAlreadyApplied
        aux2Value = value
        isAuxAudioAlreadyApplied = false
        isApplyingMIDIUpdate = false
    }

    func setFilterFromMIDI(_ value: Double) {
        isApplyingMIDIUpdate = true
        filterValue = value
        isApplyingMIDIUpdate = false
    }

    func flushPendingUIPublishIfNeeded() {
        guard hasPendingUIPublish else { return }
        hasPendingUIPublish = false
        objectWillChange.send()
    }

    // MARK: - Volume & Gate

    private var isFilterClosed: Bool {
        filterValue <= 0.5 || filterValue >= 99.5
    }

    private func updateMuteGateVolume(ramped: Bool = true) {
        // Il filtro chiuso non passa piu' da qui: il suo gate e' sul filterNode
        // (dopo il PAD), cosi' chiudendo il filtro si spegne anche la coda del PAD.
        let targetVolume: Float = isMuted ? 0.0 : 1.0
        guard appliedMuteGateVolume != targetVolume else { return }
        let startVolume = appliedMuteGateVolume < 0 ? targetVolume : muteGateMixer.outputVolume
        appliedMuteGateVolume = targetVolume
        if ramped {
            rampMuteGateVolume(from: startVolume, to: targetVolume)
        } else {
            bumpMuteRampGeneration()
            muteGateMixer.outputVolume = targetVolume
        }
    }

    // Mute senza salto di volume: un passaggio 1 -> 0 istantaneo fa un click,
    // che il delay/feedback di AUX2 ripete e rende ben udibile. Il volume
    // scende/sale in ~25 ms a piccoli passi, su una coda in background
    // (niente lavoro sul main thread). Un nuovo mute annulla la rampa in corso.
    private static let muteRampQueue = DispatchQueue(
        label: "com.livestemplayer.muteramp",
        qos: .userInteractive
    )
    private var muteGateRampGeneration: UInt64 = 0

    private func rampMuteGateVolume(from start: Float, to target: Float) {
        let generation = bumpMuteRampGeneration()
        let mixer = muteGateMixer
        let steps = 8
        let stepMicroseconds = 3_000 // 8 x 3 ms ~ 24 ms
        let generationBox = MuteRampGenerationBox(owner: self)

        for step in 1...steps {
            let t = Float(step) / Float(steps)
            // Curva "equal power"-ish per un fade più morbido.
            let shaped = target > start ? t * t : 1.0 - (1.0 - t) * (1.0 - t)
            let value = start + (target - start) * shaped
            Self.muteRampQueue.asyncAfter(deadline: .now() + .microseconds(stepMicroseconds * step)) {
                guard generationBox.currentGeneration() == generation else { return }
                mixer.outputVolume = (step == steps) ? target : value
            }
        }
    }

    @discardableResult
    private func bumpMuteRampGeneration() -> UInt64 {
        muteRampLock.lock()
        defer { muteRampLock.unlock() }
        muteGateRampGeneration &+= 1
        return muteGateRampGeneration
    }

    fileprivate func currentMuteRampGeneration() -> UInt64 {
        muteRampLock.lock()
        defer { muteRampLock.unlock() }
        return muteGateRampGeneration
    }
    private let muteRampLock = NSLock()

    private func updateOutputVolume() {
        player.volume = 1.0
        setFaderNodeVolume(faderVolume, ramped: true)
    }

    /// Pan dopo il Pad FX e prima di Main e mandate AUX: sposta anche la coda del PAD.
    /// AVAudioMixing.pan agisce solo sull'ingresso del mixer a valle, quindi va
    /// impostato sui nodi che entrano nel fader (CH7: sul fader, perche' li'
    /// puo' entrare l'EQ, che non ha pan).
    /// Da richiamare dopo ogni ricollegamento del canale.
    func applyPan() {
        let pan = Float(max(-100.0, min(100.0, panValue)) / 100.0)
        if hasAuxFXInStrip {
            faderMixerNode.pan = pan
            return
        }
        // Col PAD caricato il Mute Gate alimenta i due rami dry/wet: resta al
        // centro, altrimenti il pan verrebbe applicato due volte.
        muteGateMixer.pan = insertFXNode == nil ? pan : 0.0
        insertOutputAdapter.pan = pan
        insertDryAdapter.pan = pan
    }

    func applyPreInsertBypassState() {
        preInsertFXNode?.auAudioUnit.shouldBypassEffect = !isPreInsertActive
    }

    /// Imposta subito (senza rampa) i volumi dry/wet dell'Insert Pad.
    /// Bypass vero del plugin solo in Prepare con il PAD su OFF.
    func applyInsertBypassState() {
        bumpInsertFadeGeneration()
        if let unit = insertFXNode?.auAudioUnit {
            let bypass = usesHardInsertBypass && !isInsertActive
            if unit.shouldBypassEffect != bypass {
                unit.shouldBypassEffect = bypass
            }
        }
        let wet: Float = (insertFXNode != nil && isInsertActive) ? 1.0 : 0.0
        insertOutputAdapter.outputVolume = wet
        insertDryAdapter.outputVolume = 1.0 - wet
    }

    private var insertFadeGeneration: UInt64 = 0

    @discardableResult
    private func bumpInsertFadeGeneration() -> UInt64 {
        muteRampLock.lock()
        defer { muteRampLock.unlock() }
        insertFadeGeneration &+= 1
        return insertFadeGeneration
    }

    fileprivate func currentInsertFadeGeneration() -> UInt64 {
        muteRampLock.lock()
        defer { muteRampLock.unlock() }
        return insertFadeGeneration
    }

    /// Crossfade equal-power dry <-> wet in 8 passi da 3 ms, sulla stessa coda
    /// in background della rampa di mute. Un nuovo toggle annulla quello in corso
    /// e riparte dai volumi attuali.
    @discardableResult
    private func crossfadeInsert(toWet: Bool) -> UInt64 {
        guard insertFXNode != nil, insertOutputAdapter.engine != nil else {
            applyInsertBypassState()
            return currentInsertFadeGeneration()
        }
        let generation = bumpInsertFadeGeneration()
        let wetMixer = insertOutputAdapter
        let dryMixer = insertDryAdapter
        let startWet = min(1.0, max(0.0, wetMixer.outputVolume))
        let targetWet: Float = toWet ? 1.0 : 0.0
        let steps = 8
        let stepMicroseconds = 3_000
        let box = InsertFadeGenerationBox(owner: self)

        for step in 1...steps {
            let t = Float(step) / Float(steps)
            let linear = startWet + (targetWet - startWet) * t
            let wet = (step == steps) ? targetWet : sinf(linear * Float.pi / 2)
            let dry = (step == steps) ? 1.0 - targetWet : cosf(linear * Float.pi / 2)
            Self.muteRampQueue.asyncAfter(deadline: .now() + .microseconds(stepMicroseconds * step)) {
                guard box.currentGeneration() == generation else { return }
                wetMixer.outputVolume = wet
                dryMixer.outputVolume = dry
            }
        }
        return generation
    }

    /// Sfuma il ramo wet del PAD prima di sostituirne il plugin a motore acceso.
    /// Ritorna true se c'era un PAD attivo (il chiamante aspetta la rampa).
    func fadeOutInsertBeforeSwap() -> Bool {
        guard insertFXNode != nil, insertOutputAdapter.outputVolume > 0.0 else { return false }
        crossfadeInsert(toWet: false)
        return true
    }

    /// Coda seriale per i toggle ON/BYP chiesti dall'utente (UI o MIDI).
    /// shouldBypassEffect su plugin AUv2 (Waves, ecc.) puo' bloccare per
    /// 100-200 ms (reset interno / lock col render thread): fuori dal main
    /// thread la UI e i knob restano reattivi. L'ordine dei toggle resta
    /// garantito dalla coda seriale.
    private static let bypassQueue = DispatchQueue(
        label: "com.livestemplayer.fxbypass",
        qos: .userInitiated
    )

    private func applyBypassOffMain(
        _ node: AVAudioUnit?,
        bypass: Bool,
        slot: String,
        delayMilliseconds: Int = 0,
        onlyIfInsertFadeGeneration expectedGeneration: UInt64? = nil
    ) {
        guard let unit = node?.auAudioUnit else { return }
        let channelNumber = index + 1
        let box = InsertFadeGenerationBox(owner: self)
        Self.bypassQueue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds)) {
            if let expectedGeneration = expectedGeneration,
               box.currentGeneration() != expectedGeneration {
                return
            }
            let start = HostTimeClock.nowTicks()
            if unit.shouldBypassEffect != bypass {
                unit.shouldBypassEffect = bypass
            }
            let ms = HostTimeClock.milliseconds(from: start)
            if ms >= 20.0 {
                PerfLogger.shared.log(String(
                    format: "[PERF FX] CH%d %@ bypass=%@ in %.1f ms (fuori dal main thread)",
                    channelNumber, slot, bypass ? "ON" : "OFF", ms
                ))
            }
        }
    }

    func syncAudioNodeVolumes() {
        player.volume = 1.0
        appliedMuteGateVolume = -1.0
        updateMuteGateVolume(ramped: false)
        bumpFilterGateRampGeneration()
        appliedFilterGateOpen = !isFilterClosed
        filterNode.globalGain = appliedFilterGateOpen ? 0.0 : Self.filterGateClosedDB
        setFilterNodeBypass(appliedFilterBypass)
        preInsertInputAdapter.outputVolume = 1.0
        preInsertOutputAdapter.outputVolume = 1.0
        applyPreInsertBypassState()
        insertInputAdapter.outputVolume = 1.0
        applyInsertBypassState()
        applyPan()
        setFaderNodeVolume(faderVolume, ramped: false)

        if index != 7 {
            aux1SendNode.outputVolume = Float(
                min(100.0, max(0.0, aux1Value)) / 100.0
            )
            aux2SendNode.outputVolume = Float(
                min(100.0, max(0.0, aux2Value)) / 100.0
            )
        } else {
            aux1SendNode.outputVolume = 0.0
            aux2SendNode.outputVolume = 0.0
        }
    }

    // MARK: - dB Metering (PRE / POST selezionabile, Lock-Free Audio Tap -> Main Timer)

    /// Cambia il punto di misura; se il tap è già attivo viene spostato subito.
    func setMeterTapPoint(_ point: MeterTapPoint) {
        guard point != meterTapPoint else { return }
        meterTapPoint = point
        guard isMeterTapInstalled else { return }
        removeMeterTap()
        installMeterTap()
    }

    private func resolveMeterTapNode() -> AVAudioNode {
        switch meterTapPoint {
        case .pre:
            // CH1–6: uscita del player (segnale grezzo in ingresso alla strip).
            if index < 6 {
                return player
            }
            // CH7: somma delle mandate AUX1 che entra nella strip (prima del Gain).
            if hasAuxFXInStrip {
                if let engine = returnGainNode.engine,
                   let source = engine.inputConnectionPoint(for: returnGainNode, inputBus: 0)?.node {
                    return source
                }
                return returnGainNode
            }
            // CH8: nodo che alimenta la strip (ritorno FX2).
            if let engine = eqNode.engine,
               let source = engine.inputConnectionPoint(for: eqNode, inputBus: 0)?.node {
                return source
            }
            return eqNode
        case .post:
            // Dopo Gain + EQ + Pre-Insert (+ Insert Pad FX se presente), prima del fader.
            // Con il PAD OFF il segnale passa dal ramo dry (il wet e' a zero).
            if insertFXNode != nil, insertOutputAdapter.engine != nil {
                if isInsertActive {
                    return insertOutputAdapter
                }
                if insertDryAdapter.engine != nil {
                    return insertDryAdapter
                }
            }
            if hasAuxFXInStrip {
                // CH7: dopo FX1 + EQ (+ Pre-Insert), prima del fader.
                if preInsertFXNode != nil, preInsertOutputAdapter.engine != nil {
                    return preInsertOutputAdapter
                }
                return eqNode
            }
            return muteGateMixer
        }
    }

    func installMeterTap() {
        guard !isMeterTapInstalled, eqNode.engine != nil else {
            return
        }

        let tapNode = resolveMeterTapNode()
        guard tapNode.engine != nil else {
            return
        }

        let accumulator = meterAccumulator
        let glitchTracker = tapGlitchTracker
        glitchTracker.resetTiming()

        tapNode.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: nil
        ) { buffer, when in
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0,
                  let channelData = buffer.floatChannelData else {
                return
            }

            let channelCount = Int(buffer.format.channelCount)
            var peak: Float = 0.0
            for ch in 0..<channelCount {
                var channelPeak: Float = 0.0
                vDSP_maxmgv(channelData[ch], 1, &channelPeak, vDSP_Length(frameCount))
                if channelPeak > peak {
                    peak = channelPeak
                }
            }

            accumulator.recordAudioThreadPeak(peak)
            glitchTracker.recordTapObservation(
                peakLinear: peak,
                frameCount: frameCount,
                sampleRate: buffer.format.sampleRate,
                when: when
            )
        }

        meterTapNode = tapNode
        isMeterTapInstalled = true
    }

    func removeMeterTap() {
        guard isMeterTapInstalled else { return }
        (meterTapNode ?? eqNode).removeTap(onBus: 0)
        meterTapNode = nil
        isMeterTapInstalled = false
        meterAccumulator.resetPending()
        tapGlitchTracker.resetTiming()
    }

    func updateMeterSnapshot(now: CFAbsoluteTime) {
        meterAccumulator.updateSnapshot(now: now)
        tapGlitchTracker.flushAndLogIfNeeded()
    }

    /// Solo diagnostica dei tap, senza aggiornare i meter (tick saltati).
    func flushTapDiagnostics() {
        tapGlitchTracker.flushAndLogIfNeeded()
    }

    // MARK: - SSL 4000E EQ (HF, HMF, LMF, LF; il Live Sweep Filter e' su filterNode)

    static let hfFreqStops: [(norm: Double, value: Double)] = [
        (0.0, 1500.0), (1.0 / 6.0, 2000.0), (2.0 / 6.0, 5000.0),
        (0.5, 8000.0), (4.0 / 6.0, 10000.0), (5.0 / 6.0, 14000.0), (1.0, 16000.0)
    ]

    static let hmfFreqStops: [(norm: Double, value: Double)] = [
        (0.0, 600.0), (1.0 / 6.0, 800.0), (2.0 / 6.0, 1500.0),
        (0.5, 3000.0), (4.0 / 6.0, 4500.0), (5.0 / 6.0, 6000.0), (1.0, 7000.0)
    ]

    static let lmfFreqStops: [(norm: Double, value: Double)] = [
        (0.0, 200.0), (1.0 / 6.0, 300.0), (2.0 / 6.0, 800.0),
        (0.5, 1000.0), (4.0 / 6.0, 1500.0), (5.0 / 6.0, 2000.0), (1.0, 2500.0)
    ]

    static let lfFreqStops: [(norm: Double, value: Double)] = [
        (0.0, 30.0), (0.17, 50.0), (0.34, 100.0),
        (0.50, 200.0), (0.75, 300.0), (1.0, 450.0)
    ]

    static let sslQStops: [(norm: Double, value: Double)] = [
        (0.0, 3.0), (0.25, 2.0), (0.50, 1.5), (0.75, 1.0), (1.0, 0.5)
    ]

    static func sslInterpolate(norm: Double, stops: [(norm: Double, value: Double)]) -> Double {
        guard let first = stops.first, let last = stops.last else { return 0.0 }
        let clamped = max(0.0, min(1.0, norm))
        if clamped <= first.norm { return first.value }
        if clamped >= last.norm { return last.value }
        for i in 0..<(stops.count - 1) {
            let p0 = stops[i]
            let p1 = stops[i + 1]
            if clamped >= p0.norm && clamped <= p1.norm {
                let span = max(1e-9, p1.norm - p0.norm)
                let t = (clamped - p0.norm) / span
                return p0.value + t * (p1.value - p0.value)
            }
        }
        return last.value
    }

    static func sslNormalize(value: Double, stops: [(norm: Double, value: Double)]) -> Double {
        guard let first = stops.first, let last = stops.last else { return 0.5 }
        let isDescending = last.value < first.value
        if isDescending {
            let clamped = max(last.value, min(first.value, value))
            if clamped >= first.value { return first.norm }
            if clamped <= last.value { return last.norm }
            for i in 0..<(stops.count - 1) {
                let p0 = stops[i]
                let p1 = stops[i + 1]
                if clamped <= p0.value && clamped >= p1.value {
                    let span = p0.value - p1.value
                    let t = span > 1e-9 ? (p0.value - clamped) / span : 0.0
                    return p0.norm + t * (p1.norm - p0.norm)
                }
            }
            return last.norm
        } else {
            let clamped = max(first.value, min(last.value, value))
            if clamped <= first.value { return first.norm }
            if clamped >= last.value { return last.norm }
            for i in 0..<(stops.count - 1) {
                let p0 = stops[i]
                let p1 = stops[i + 1]
                if clamped >= p0.value && clamped <= p1.value {
                    let span = p1.value - p0.value
                    let t = span > 1e-9 ? (clamped - p0.value) / span : 0.0
                    return p0.norm + t * (p1.norm - p0.norm)
                }
            }
            return last.norm
        }
    }

    static func qFactor(fromBandwidth bandwidth: Double) -> Double {
        let clampedBW = max(0.05, min(5.0, bandwidth))
        return 1.0 / (2.0 * sinh(log(2.0) * 0.5 * clampedBW))
    }

    static func bandwidth(fromQFactor q: Double) -> Double {
        let clampedQ = max(0.2, min(12.0, q))
        return max(0.05, min(5.0, (2.0 / log(2.0)) * asinh(1.0 / (2.0 * clampedQ))))
    }

    func resetStudioEQToDefaults() {
        isEQEnabled = true
        lfGainDB = 0.0
        lfFreqHz = 100.0
        isLFBell = false
        lmfGainDB = 0.0
        lmfFreqHz = 1000.0
        lmfQ = 1.5
        hmfGainDB = 0.0
        hmfFreqHz = 3000.0
        hmfQ = 1.5
        hfGainDB = 0.0
        hfFreqHz = 8000.0
        isHFBell = false
    }

    func resetStudioEQForLiveSetInitialState() {
        isEQEnabled = false
        lfGainDB = 0.0
        lfFreqHz = 100.0
        isLFBell = false
        lmfGainDB = 0.0
        lmfFreqHz = 1000.0
        lmfQ = 1.5
        hmfGainDB = 0.0
        hmfFreqHz = 3000.0
        hmfQ = 1.5
        hfGainDB = 0.0
        hfFreqHz = 8000.0
        isHFBell = false
    }

    static func configureSSL4000EQBands(
        on targetEQNode: AVAudioUnitEQ,
        isEQEnabled: Bool,
        lfGainDB: Double,
        lfFreqHz: Double,
        isLFBell: Bool,
        lmfGainDB: Double,
        lmfFreqHz: Double,
        lmfQ: Double,
        hmfGainDB: Double,
        hmfFreqHz: Double,
        hmfQ: Double,
        hfGainDB: Double,
        hfFreqHz: Double,
        isHFBell: Bool
    ) {
        guard targetEQNode.bands.count >= 4 else { return }

        // Band 0: LF (30..450 Hz, -15..+15 dB, Shelf / Bell)
        let lf = targetEQNode.bands[0]
        lf.filterType = isLFBell ? .parametric : .lowShelf
        lf.frequency = Float(max(30.0, min(450.0, lfFreqHz)))
        lf.bandwidth = 1.2
        lf.gain = Float(max(-15.0, min(15.0, lfGainDB)))
        lf.bypass = !isEQEnabled || abs(lfGainDB) < 0.01

        // Band 1: LMF (200..2500 Hz, -15..+15 dB, Q 0.5..3.0)
        let lmf = targetEQNode.bands[1]
        lmf.filterType = .parametric
        lmf.frequency = Float(max(200.0, min(2500.0, lmfFreqHz)))
        lmf.bandwidth = Float(bandwidth(fromQFactor: max(0.5, min(3.0, lmfQ))))
        lmf.gain = Float(max(-15.0, min(15.0, lmfGainDB)))
        lmf.bypass = !isEQEnabled || abs(lmfGainDB) < 0.01

        // Band 2: HMF (600..7000 Hz, -15..+15 dB, Q 0.5..3.0)
        let hmf = targetEQNode.bands[2]
        hmf.filterType = .parametric
        hmf.frequency = Float(max(600.0, min(7000.0, hmfFreqHz)))
        hmf.bandwidth = Float(bandwidth(fromQFactor: max(0.5, min(3.0, hmfQ))))
        hmf.gain = Float(max(-15.0, min(15.0, hmfGainDB)))
        hmf.bypass = !isEQEnabled || abs(hmfGainDB) < 0.01

        // Band 3: HF (1500..16000 Hz, -15..+15 dB, Shelf / Bell)
        let hf = targetEQNode.bands[3]
        hf.filterType = isHFBell ? .parametric : .highShelf
        hf.frequency = Float(max(1500.0, min(16000.0, hfFreqHz)))
        hf.bandwidth = 1.2
        hf.gain = Float(max(-15.0, min(15.0, hfGainDB)))
        hf.bypass = !isEQEnabled || abs(hfGainDB) < 0.01
    }

    private func setupEQBands() {
        eqNode.bypass = true
        eqNode.globalGain = 0.0

        let lf = eqNode.bands[0]
        lf.filterType = .lowShelf
        lf.frequency = 100.0
        lf.bandwidth = 1.2
        lf.gain = 0.0
        lf.bypass = true

        let lmf = eqNode.bands[1]
        lmf.filterType = .parametric
        lmf.frequency = 1000.0
        lmf.bandwidth = Float(Self.bandwidth(fromQFactor: 1.5))
        lmf.gain = 0.0
        lmf.bypass = true

        let hmf = eqNode.bands[2]
        hmf.filterType = .parametric
        hmf.frequency = 3000.0
        hmf.bandwidth = Float(Self.bandwidth(fromQFactor: 1.5))
        hmf.gain = 0.0
        hmf.bypass = true

        let hf = eqNode.bands[3]
        hf.filterType = .highShelf
        hf.frequency = 8000.0
        hf.bandwidth = 1.2
        hf.gain = 0.0
        hf.bypass = true

        // Gain del ritorno AUX1 (CH7): solo globalGain, banda sempre spenta.
        returnGainNode.bypass = true
        returnGainNode.globalGain = 0.0
        returnGainNode.bands[0].bypass = true

        // Filter live DJ (Row 3 MIDI): nodo dedicato dopo l'Insert Pad FX
        // (CH1-6, CH8) o prima dell'effetto AUX1 (CH7).
        filterNode.bypass = true
        filterNode.globalGain = 0.0
        filterNode.bands[0].bypass = true
        appliedFilterBypass = true
        appliedFilterType = nil
        appliedFilterBandwidth = -1.0
        appliedFilterGateOpen = true

        applyEQSettings()
    }

    func applyEQSettings() {
        guard eqNode.bands.count >= 4 else { return }

        Self.configureSSL4000EQBands(
            on: eqNode,
            isEQEnabled: isEQEnabled,
            lfGainDB: lfGainDB,
            lfFreqHz: lfFreqHz,
            isLFBell: isLFBell,
            lmfGainDB: lmfGainDB,
            lmfFreqHz: lmfFreqHz,
            lmfQ: lmfQ,
            hmfGainDB: hmfGainDB,
            hmfFreqHz: hmfFreqHz,
            hmfQ: hmfQ,
            hfGainDB: hfGainDB,
            hfFreqHz: hfFreqHz,
            isHFBell: isHFBell
        )

        // Unity gain a 0 dB sul Gain knob (sempre live).
        let clampedGain = Float(max(-12.0, min(12.0, gainValue)))
        if hasAuxFXInStrip {
            // CH7: il Gain sta prima dell'effetto AUX, l'EQ dopo.
            eqNode.globalGain = 0.0
            returnGainNode.globalGain = clampedGain
            let gainBypass = abs(gainValue) < 0.01
            if returnGainNode.bypass != gainBypass {
                returnGainNode.bypass = gainBypass
            }
        } else {
            eqNode.globalGain = clampedGain
        }

        updateMasterEQNodeBypassState()
    }

    private func updateMasterEQNodeBypassState() {
        let studioEQActive = isEQEnabled
        let hasActiveStudioBand = studioEQActive && (
            abs(lfGainDB) >= 0.01 ||
            abs(lmfGainDB) >= 0.01 ||
            abs(hmfGainDB) >= 0.01 ||
            abs(hfGainDB) >= 0.01
        )
        let hasActiveGain = !hasAuxFXInStrip && abs(gainValue) >= 0.01
        let targetBypass = !(hasActiveStudioBand || hasActiveGain)
        if eqNode.bypass != targetBypass {
            eqNode.bypass = targetBypass
        }
    }

    // MARK: - Filter

    private func setFilterNodeBypass(_ bypass: Bool) {
        if filterNode.bands[0].bypass != bypass {
            filterNode.bands[0].bypass = bypass
        }
        if filterNode.bypass != bypass {
            filterNode.bypass = bypass
        }
    }

    /// Gate del filtro tutto chiuso, sul filterNode (dopo il PAD): rampa di
    /// ~24 ms sul globalGain, come la rampa del mute.
    private func updateFilterGate(ramped: Bool = true) {
        let targetOpen = !isFilterClosed
        guard appliedFilterGateOpen != targetOpen else { return }
        appliedFilterGateOpen = targetOpen
        let generation = bumpFilterGateRampGeneration()
        let targetDB: Float = targetOpen ? 0.0 : Self.filterGateClosedDB
        guard ramped else {
            filterNode.globalGain = targetDB
            return
        }

        let node = filterNode
        let startAmp = Self.amplitude(fromDB: node.globalGain)
        let targetAmp: Float = targetOpen ? 1.0 : 0.0
        let steps = 8
        let stepMicroseconds = 3_000
        let box = FilterGateGenerationBox(owner: self)

        for step in 1...steps {
            let t = Float(step) / Float(steps)
            let shaped = targetAmp > startAmp ? t * t : 1.0 - (1.0 - t) * (1.0 - t)
            let amp = startAmp + (targetAmp - startAmp) * shaped
            let db = (step == steps) ? targetDB : Self.decibels(fromAmplitude: amp)
            Self.muteRampQueue.asyncAfter(deadline: .now() + .microseconds(stepMicroseconds * step)) {
                guard box.currentGeneration() == generation else { return }
                node.globalGain = db
            }
        }
    }

    private static let filterGateClosedDB: Float = -96.0

    private static func amplitude(fromDB db: Float) -> Float {
        db <= filterGateClosedDB ? 0.0 : powf(10.0, db / 20.0)
    }

    private static func decibels(fromAmplitude amp: Float) -> Float {
        guard amp > 0.0 else { return filterGateClosedDB }
        return max(filterGateClosedDB, min(0.0, 20.0 * log10f(amp)))
    }

    @discardableResult
    private func bumpFilterGateRampGeneration() -> UInt64 {
        muteRampLock.lock()
        defer { muteRampLock.unlock() }
        filterGateRampGeneration &+= 1
        return filterGateRampGeneration
    }

    fileprivate func currentFilterGateRampGeneration() -> UInt64 {
        muteRampLock.lock()
        defer { muteRampLock.unlock() }
        return filterGateRampGeneration
    }

    func applyFilter() {
        guard filterNode.bands.count > 0 else { return }

        let startTicks = HostTimeClock.nowTicks()
        let filterBand = filterNode.bands[0]
        let val = min(100.0, max(0.0, filterValue))
        let newMode: FilterLogMode
        var resolvedFreq: Float = 0.0

        if abs(val - 50.0) < 0.5 {
            newMode = .bypass
            let wasGateClosed = !appliedFilterGateOpen
            updateFilterGate()
            if !appliedFilterBypass {
                appliedFilterBypass = true
                if wasGateClosed {
                    // Da tutto chiuso al centro in un colpo solo: il bypass
                    // aspetta la fine della rampa del gate, altrimenti il
                    // segnale tornerebbe a 0 dB di colpo (click).
                    let generation = currentFilterGateRampGeneration()
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                        guard let self = self,
                              self.appliedFilterBypass,
                              self.currentFilterGateRampGeneration() == generation else { return }
                        self.setFilterNodeBypass(true)
                    }
                } else {
                    setFilterNodeBypass(true)
                }
            }
        } else {
            if appliedFilterBypass {
                appliedFilterBypass = false
                setFilterNodeBypass(false)
            }

            let movement = min(1.0, abs(val - 50.0) / 50.0)
            if appliedFilterBandwidth != 0.20 {
                filterBand.bandwidth = 0.20
                appliedFilterBandwidth = 0.20
            }

            if val < 50.0 {
                newMode = .lowPass
                if appliedFilterType != .resonantLowPass {
                    filterBand.filterType = .resonantLowPass
                    appliedFilterType = .resonantLowPass
                }
                resolvedFreq = Float(
                    18000.0 * pow(20.0 / 18000.0, movement)
                )
                filterBand.frequency = resolvedFreq
            } else {
                newMode = .highPass
                if appliedFilterType != .resonantHighPass {
                    filterBand.filterType = .resonantHighPass
                    appliedFilterType = .resonantHighPass
                }
                resolvedFreq = Float(
                    40.0 * pow(20000.0 / 40.0, movement)
                )
                filterBand.frequency = resolvedFreq
            }

            updateFilterGate()
        }

        let endTicks = HostTimeClock.nowTicks()
        let execMs = HostTimeClock.milliseconds(from: startTicks, to: endTicks)
        let closedNow = isFilterClosed

        if filterWindowStartTicks == 0 {
            filterWindowStartTicks = endTicks
        }

        filterBurstCount += 1
        filterTotalExecMs += execMs
        if execMs > filterMaxExecMs {
            filterMaxExecMs = execMs
        }
        if newMode != lastLoggedFilterMode {
            filterModeSwitchCount += 1
            lastLoggedFilterMode = newMode
        }
        if closedNow != lastLoggedFilterClosed {
            filterMuteToggleCount += 1
            lastLoggedFilterClosed = closedNow
        }

        if execMs >= 8.0 {
            PerfLogger.shared.log(String(
                format: "[LAG FILTER] CH%d applyFilter lento: %.2f ms (val=%.1f mode=%@ freq=%.0f Hz gateClosed=%@)",
                index + 1,
                execMs,
                val,
                newMode.rawValue,
                resolvedFreq,
                closedNow ? "YES" : "NO"
            ))
        }

        let windowMs = HostTimeClock.milliseconds(from: filterWindowStartTicks, to: endTicks)
        if windowMs >= 500.0 {
            let avgMs = filterTotalExecMs / Double(max(1, filterBurstCount))
            if filterMaxExecMs >= 4.0 || avgMs >= 1.0 {
                let ratePerSec = Double(filterBurstCount) / (windowMs / 1000.0)
                PerfLogger.shared.log(String(
                    format: "[PERF FILTER] CH%d burst=%d in %.0f ms (%.0f/s) avg=%.2f ms max=%.2f ms modeSwitch=%d gateToggle=%d val=%.1f (%@ %.0f Hz)",
                    index + 1,
                    filterBurstCount,
                    windowMs,
                    ratePerSec,
                    avgMs,
                    filterMaxExecMs,
                    filterModeSwitchCount,
                    filterMuteToggleCount,
                    val,
                    newMode.rawValue,
                    resolvedFreq
                ))
            }
            filterWindowStartTicks = endTicks
            filterBurstCount = 0
            filterTotalExecMs = 0.0
            filterMaxExecMs = 0.0
            filterModeSwitchCount = 0
            filterMuteToggleCount = 0
        }
    }

    // MARK: - Audio Loading

    func loadAndPlay(url: URL, loop: Bool = false) {
        loadFile(url: url, loop: loop, autoPlay: true)
    }

    private func ensureEngineReady(_ eng: AVAudioEngine) -> Bool {
        guard player.engine === eng else { return false }

        if !eng.isRunning {
            do {
                eng.prepare()
                try eng.start()
            } catch {
                print("[AUDIO ENGINE ERROR] Impossibile avviare l'engine sul canale \(index + 1): \(error)")
                return false
            }
        } else {
            eng.prepare()
        }

        return eng.isRunning && player.engine === eng
    }

    private static let targetNormalizationDB: Float = -12.0
    private static let targetNormalizationLinear: Float = powf(10.0, -12.0 / 20.0)
    private static let normalizationToleranceDB: Float = 0.08
    private static let minimumAudiblePeakLinear: Float = 0.0001
    private static let fileLocksGuard = NSLock()
    private static var fileLocksByPath: [String: NSLock] = [:]

    private static func fileLock(for url: URL) -> NSLock {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        fileLocksGuard.lock()
        defer { fileLocksGuard.unlock() }
        if let existing = fileLocksByPath[key] {
            return existing
        }
        let created = NSLock()
        fileLocksByPath[key] = created
        return created
    }

    private static func measurePeakLinear(in buffer: AVAudioPCMBuffer) -> Float {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0,
              let channelData = buffer.floatChannelData else {
            return 0.0
        }

        let channelCount = Int(buffer.format.channelCount)
        var maxPeak: Float = 0.0
        for ch in 0..<channelCount {
            var chPeak: Float = 0.0
            vDSP_maxmgv(channelData[ch], 1, &chPeak, vDSP_Length(frameCount))
            if chPeak > maxPeak {
                maxPeak = chPeak
            }
        }
        return maxPeak.isFinite ? maxPeak : 0.0
    }

    private static func scaleBuffer(_ buffer: AVAudioPCMBuffer, by gain: Float) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0,
              let channelData = buffer.floatChannelData else {
            return
        }

        let channelCount = Int(buffer.format.channelCount)
        var g = gain
        for ch in 0..<channelCount {
            vDSP_vsmul(channelData[ch], 1, &g, channelData[ch], 1, vDSP_Length(frameCount))
        }
    }

    private static func isWritablePCMFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ext == "wav" || ext == "aif" || ext == "aiff" else {
            return false
        }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    private static func writeNormalizedPCMBuffer(
        _ buffer: AVAudioPCMBuffer,
        settings: [String: Any],
        replacing url: URL
    ) -> AVAudioFile? {
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".__norm_\(UUID().uuidString).\(url.pathExtension)")

        do {
            do {
                let outFile = try AVAudioFile(forWriting: tempURL, settings: settings)
                try outFile.write(from: buffer)
            }

            _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            return try AVAudioFile(forReading: url)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            print("[AUDIO NORM WARN] Impossibile salvare '\(url.lastPathComponent)' su disco: \(error.localizedDescription)")
            return nil
        }
    }

    private static func normalizeWritablePCMFileIfNeeded(
        url: URL,
        channelIndex: Int
    ) -> Bool {
        guard isWritablePCMFile(url) else { return false }

        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".__norm_\(UUID().uuidString).\(url.pathExtension)")

        do {
            let chunkSize: AVAudioFrameCount = 65536
            var measuredPeak: Float = 0.0
            let origSettings: [String: Any]
            let procFormat: AVAudioFormat
            let totalFrames: AVAudioFramePosition

            do {
                let probeFile = try AVAudioFile(forReading: url)
                origSettings = probeFile.fileFormat.settings
                procFormat = probeFile.processingFormat
                totalFrames = probeFile.length

                guard totalFrames > 0,
                      let chunk = AVAudioPCMBuffer(
                        pcmFormat: procFormat,
                        frameCapacity: chunkSize
                      ) else {
                    return false
                }

                while probeFile.framePosition < totalFrames {
                    let remaining = totalFrames - probeFile.framePosition
                    let count = min(chunkSize, AVAudioFrameCount(remaining))
                    chunk.frameLength = 0
                    try probeFile.read(into: chunk, frameCount: count)
                    if chunk.frameLength == 0 { break }
                    let p = measurePeakLinear(in: chunk)
                    if p > measuredPeak {
                        measuredPeak = p
                    }
                }
            }

            guard measuredPeak > minimumAudiblePeakLinear else { return true }
            let peakDB = 20.0 * log10f(measuredPeak)
            guard abs(peakDB - targetNormalizationDB) > normalizationToleranceDB else {
                return true
            }

            let gain = targetNormalizationLinear / measuredPeak
            let gainDB = 20.0 * log10f(gain)

            do {
                let inFile = try AVAudioFile(forReading: url)
                let outFile = try AVAudioFile(forWriting: tempURL, settings: origSettings)
                guard let chunk = AVAudioPCMBuffer(
                    pcmFormat: procFormat,
                    frameCapacity: chunkSize
                ) else {
                    return false
                }

                while inFile.framePosition < inFile.length {
                    let remaining = inFile.length - inFile.framePosition
                    let count = min(chunkSize, AVAudioFrameCount(remaining))
                    chunk.frameLength = 0
                    try inFile.read(into: chunk, frameCount: count)
                    if chunk.frameLength == 0 { break }
                    scaleBuffer(chunk, by: gain)
                    try outFile.write(from: chunk)
                }
            }

            _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            print("[AUDIO NORM] CH \(channelIndex + 1) '\(url.lastPathComponent)': \(String(format: "%.2f", peakDB)) dBFS -> -12.00 dBFS (gain \(String(format: "%+.2f", gainDB)) dB)")
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            print("[AUDIO NORM WARN] Normalizzazione su disco fallita per '\(url.lastPathComponent)': \(error.localizedDescription)")
            return false
        }
    }

    static func decodeStereoBuffer(
        from url: URL,
        channelIndex: Int,
        skipNormalization: Bool = false
    ) -> (file: AVAudioFile, buffer: AVAudioPCMBuffer)? {
        let pathLock = fileLock(for: url)
        pathLock.lock()
        defer { pathLock.unlock() }

        do {
            var openedFile: AVAudioFile? = try AVAudioFile(forReading: url)
            guard let initialFile = openedFile else { return nil }
            let totalSourceFrames = initialFile.length

            guard totalSourceFrames > 0 else {
                print("[ERRORE AUDIO] File vuoto per \(url.lastPathComponent)")
                return nil
            }

            let sourceFormat = initialFile.processingFormat
            let target = Self.targetFormat

            if sourceFormat == target {
                guard let capacity = AVAudioFrameCount(exactly: totalSourceFrames),
                      let directBuffer = AVAudioPCMBuffer(
                        pcmFormat: target,
                        frameCapacity: capacity
                      ) else {
                    print("[ERRORE AUDIO] Impossibile allocare buffer diretto per \(url.lastPathComponent)")
                    return nil
                }

                let origSettings = initialFile.fileFormat.settings
                try initialFile.read(into: directBuffer)
                guard directBuffer.frameLength > 0 else { return nil }

                if !skipNormalization {
                    let peak = measurePeakLinear(in: directBuffer)
                    if peak > minimumAudiblePeakLinear {
                        let peakDB = 20.0 * log10f(peak)
                        if abs(peakDB - targetNormalizationDB) > normalizationToleranceDB {
                            let gain = targetNormalizationLinear / peak
                            scaleBuffer(directBuffer, by: gain)
                            let gainDB = 20.0 * log10f(gain)

                            if isWritablePCMFile(url) {
                                openedFile = nil
                                if let updatedFile = writeNormalizedPCMBuffer(
                                    directBuffer,
                                    settings: origSettings,
                                    replacing: url
                                ) {
                                    print("[AUDIO NORM] CH \(channelIndex + 1) '\(url.lastPathComponent)': \(String(format: "%.2f", peakDB)) dBFS -> -12.00 dBFS (gain \(String(format: "%+.2f", gainDB)) dB)")
                                    return (updatedFile, directBuffer)
                                }
                                print("[AUDIO NORM] CH \(channelIndex + 1) '\(url.lastPathComponent)' (RAM): \(String(format: "%.2f", peakDB)) dBFS -> -12.00 dBFS (gain \(String(format: "%+.2f", gainDB)) dB)")
                                openedFile = try AVAudioFile(forReading: url)
                            } else {
                                print("[AUDIO NORM] CH \(channelIndex + 1) '\(url.lastPathComponent)' (RAM): \(String(format: "%.2f", peakDB)) dBFS -> -12.00 dBFS (gain \(String(format: "%+.2f", gainDB)) dB)")
                            }
                        }
                    }
                }

                guard let finalFile = openedFile else { return nil }
                return (finalFile, directBuffer)
            }

            // Per file PCM con sample rate / canali diversi dal target, normalizza su disco prima della conversione (una volta sola).
            let normalizedOnDisk: Bool
            if !skipNormalization && isWritablePCMFile(url) {
                openedFile = nil
                normalizedOnDisk = normalizeWritablePCMFileIfNeeded(url: url, channelIndex: channelIndex)
                openedFile = try AVAudioFile(forReading: url)
            } else {
                normalizedOnDisk = false
            }

            guard let file = openedFile else { return nil }

            guard let converter = AVAudioConverter(
                from: file.processingFormat,
                to: target
            ) else {
                print("[AUDIO CONVERT ERROR] Impossibile creare AVAudioConverter per CH \(channelIndex + 1)")
                return nil
            }

            let convSourceFormat = file.processingFormat
            let convTotalSourceFrames = file.length
            let ratio = target.sampleRate / convSourceFormat.sampleRate
            let estimatedOutFrames = ceil(Double(convTotalSourceFrames) * ratio) + 128.0
            let maxOutCapacity = AVAudioFrameCount(max(1.0, estimatedOutFrames))

            guard let outBuffer = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: maxOutCapacity
            ),
            let outChannels = outBuffer.floatChannelData else {
                return nil
            }

            let inputChunkCapacity: AVAudioFrameCount = 65536
            let outputChunkCapacity = AVAudioFrameCount(
                max(1024.0, ceil(Double(inputChunkCapacity) * ratio) + 64.0)
            )

            guard let chunkInput = AVAudioPCMBuffer(
                pcmFormat: convSourceFormat,
                frameCapacity: inputChunkCapacity
            ),
            let chunkOutput = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: outputChunkCapacity
            ),
            let chunkOutChannels = chunkOutput.floatChannelData else {
                return nil
            }

            var writtenFrames: AVAudioFrameCount = 0
            var reachedEOF = false
            let channelCount = Int(target.channelCount)

            while true {
                chunkOutput.frameLength = 0
                var convError: NSError?

                let status = converter.convert(
                    to: chunkOutput,
                    error: &convError
                ) { inPacketCount, outStatus in
                    if reachedEOF {
                        outStatus.pointee = .endOfStream
                        return nil
                    }

                    let remaining = file.length - file.framePosition
                    if remaining <= 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }

                    let framesToRead = min(
                        inPacketCount,
                        min(inputChunkCapacity, AVAudioFrameCount(remaining))
                    )
                    chunkInput.frameLength = 0

                    do {
                        try file.read(into: chunkInput, frameCount: framesToRead)
                    } catch {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }

                    if chunkInput.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }

                    outStatus.pointee = .haveData
                    return chunkInput
                }

                if status == .error || convError != nil {
                    print("[AUDIO CONVERT ERROR] CH \(channelIndex + 1): \(convError?.localizedDescription ?? "errore sconosciuto")")
                    return nil
                }

                let framesProduced = chunkOutput.frameLength
                if framesProduced > 0 {
                    let availableSpace = maxOutCapacity - writtenFrames
                    let framesToCopy = min(framesProduced, availableSpace)

                    if framesToCopy > 0 {
                        let byteCount = Int(framesToCopy) * MemoryLayout<Float>.size
                        for ch in 0..<channelCount {
                            memcpy(
                                outChannels[ch].advanced(by: Int(writtenFrames)),
                                chunkOutChannels[ch],
                                byteCount
                            )
                        }
                        writtenFrames += framesToCopy
                    }
                }

                if status == .endOfStream || (reachedEOF && framesProduced == 0) {
                    break
                }
            }

            guard writtenFrames > 0 else {
                print("[ERRORE AUDIO] Nessun frame convertito per \(url.lastPathComponent)")
                return nil
            }

            outBuffer.frameLength = writtenFrames

            // Per formati compressi o sola lettura (.mp3/.m4a/.flac), normalizza il buffer in memoria se non è già a -12 dB.
            if !skipNormalization && !normalizedOnDisk {
                let peak = measurePeakLinear(in: outBuffer)
                if peak > minimumAudiblePeakLinear {
                    let peakDB = 20.0 * log10f(peak)
                    if abs(peakDB - targetNormalizationDB) > normalizationToleranceDB {
                        let gain = targetNormalizationLinear / peak
                        scaleBuffer(outBuffer, by: gain)
                        let gainDB = 20.0 * log10f(gain)
                        print("[AUDIO NORM] CH \(channelIndex + 1) '\(url.lastPathComponent)' (RAM): \(String(format: "%.2f", peakDB)) dBFS -> -12.00 dBFS (gain \(String(format: "%+.2f", gainDB)) dB)")
                    }
                }
            }

            return (file, outBuffer)

        } catch {
            print("[ERRORE AUDIO] \(error)")
            return nil
        }
    }

    private static func fileFingerprint(for url: URL) -> (modDate: Date?, size: UInt64?) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (nil, nil)
        }
        let modDate = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.uint64Value
        return (modDate, size)
    }

    func reusableDecodedAudio(for url: URL) -> (file: AVAudioFile, buffer: AVAudioPCMBuffer)? {
        guard let existingFile = currentFile,
              let existingBuffer = stereoBuffer,
              existingBuffer.frameLength > 0 else {
            return nil
        }

        let currentPath = existingFile.url.standardizedFileURL.resolvingSymlinksInPath().path
        let candidatePath = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard currentPath == candidatePath else { return nil }

        let fp = Self.fileFingerprint(for: url)
        guard let loadedSize = loadedFileSize,
              let diskSize = fp.size,
              loadedSize == diskSize,
              loadedFileModificationDate == fp.modDate else {
            return nil
        }

        return (existingFile, existingBuffer)
    }

    private func releaseBufferAsynchronously(_ buffer: AVAudioPCMBuffer?) {
        guard let buffer = buffer else { return }
        Self.bufferReleaseQueue.async {
            _ = buffer
        }
    }

    func invalidateScheduleToken() {
        scheduleStateLock.lock()
        activeScheduleToken &+= 1
        playbackActiveFlag = false
        scheduleStateLock.unlock()
        isPreparedAtFrameZero = false
    }

    /// Vero se il completion handler non corrisponde alla vera fine del brano.
    private func isSpuriousPlaybackCompletion() -> Bool {
        let engineRunning = player.engine?.isRunning ?? false
        let total = totalTimelineFramesCount
        let sampleRate = stereoBuffer?.format.sampleRate ?? Self.targetFormat.sampleRate
        let marginFrames = AVAudioFramePosition(max(1.0, sampleRate) * 1.0) // 1 s

        if !engineRunning {
            PerfLogger.shared.log("[PLAYBACK WARN] CH\(index + 1): completion con engine fermo -> ignorato (non è fine traccia)")
            return true
        }
        if total > 0,
           let frame = resolvedCurrentFrame(atHostTime: mach_absolute_time()),
           frame < total - marginFrames {
            PerfLogger.shared.log(String(
                format: "[PLAYBACK WARN] CH%d: completion a %.1fs su %.1fs -> ignorato (non è fine traccia)",
                index + 1,
                Double(frame) / sampleRate,
                Double(total) / sampleRate
            ))
            return true
        }
        return false
    }

    private func setPlaybackActive(_ active: Bool) {
        scheduleStateLock.lock()
        playbackActiveFlag = active
        scheduleStateLock.unlock()
    }

    func firstNonSilentFrame(
        thresholdLinear: Float = powf(10.0, -52.0 / 20.0)
    ) -> (frame: AVAudioFramePosition, sampleRate: Double)? {
        guard let buffer = stereoBuffer,
              let channelData = buffer.floatChannelData else {
            return nil
        }

        let totalFrames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard totalFrames > 0, channelCount > 0 else {
            return nil
        }

        let blockSize = 256
        let confirmFrames = min(totalFrames, 512)
        var offset = 0

        while offset < totalFrames {
            let count = min(blockSize, totalFrames - offset)
            var blockPeak: Float = 0.0
            for ch in 0..<channelCount {
                var chPeak: Float = 0.0
                vDSP_maxmgv(
                    channelData[ch].advanced(by: offset),
                    1,
                    &chPeak,
                    vDSP_Length(count)
                )
                if chPeak.isFinite && chPeak > blockPeak {
                    blockPeak = chPeak
                }
            }

            if blockPeak >= thresholdLinear {
                let endIdx = min(totalFrames, offset + count)
                for idx in offset..<endIdx {
                    var sampleAbs: Float = 0.0
                    for ch in 0..<channelCount {
                        let v = abs(channelData[ch][idx])
                        if v.isFinite && v > sampleAbs {
                            sampleAbs = v
                        }
                    }

                    if sampleAbs >= thresholdLinear {
                        let checkCount = min(confirmFrames, totalFrames - idx)
                        let step = max(1, checkCount / 64)
                        var activeSamples = 0
                        var probe = idx
                        while probe < idx + checkCount {
                            for ch in 0..<channelCount {
                                let v = abs(channelData[ch][probe])
                                if v.isFinite && v >= thresholdLinear * 0.45 {
                                    activeSamples += 1
                                    break
                                }
                            }
                            if activeSamples >= 2 {
                                return (AVAudioFramePosition(idx), buffer.format.sampleRate)
                            }
                            probe += step
                        }
                        if checkCount <= 2 {
                            return (AVAudioFramePosition(idx), buffer.format.sampleRate)
                        }
                    }
                }
            }

            offset += count
        }

        return nil
    }

    private func resolvedShiftFrames(sampleRate: Double) -> AVAudioFramePosition {
        guard index < 6, trackShiftBeats != 0 else { return 0 }
        let safeBPM = max(20.0, trackShiftBPM)
        let secondsPerBeat = 60.0 / safeBPM
        let shiftSeconds = Double(trackShiftBeats) * secondsPerBeat
        return AVAudioFramePosition((shiftSeconds * sampleRate).rounded())
    }

    private func timelineGeometry(for buffer: AVAudioPCMBuffer) -> (
        leadingSilenceFrames: AVAudioFramePosition,
        sourceStartBaseFrame: AVAudioFramePosition,
        sourceAvailableFrames: AVAudioFramePosition,
        totalTimelineFrames: AVAudioFramePosition
    ) {
        let totalBufferFrames = AVAudioFramePosition(buffer.frameLength)
        let sampleRate = buffer.format.sampleRate > 0
            ? buffer.format.sampleRate
            : Self.targetFormat.sampleRate
        let shiftFrames = resolvedShiftFrames(sampleRate: sampleRate)

        if shiftFrames >= 0 {
            let sourceAvailable = max(0, totalBufferFrames - trimStartFrame)
            let totalTL = sourceAvailable > 0 ? (shiftFrames + sourceAvailable) : 0
            return (shiftFrames, trimStartFrame, sourceAvailable, totalTL)
        } else {
            let baseStart = trimStartFrame + (-shiftFrames)
            let sourceAvailable = max(0, totalBufferFrames - baseStart)
            return (0, baseStart, sourceAvailable, sourceAvailable)
        }
    }

    var totalTimelineFramesCount: AVAudioFramePosition {
        guard let buffer = stereoBuffer, buffer.frameLength > 0 else { return 0 }
        return timelineGeometry(for: buffer).totalTimelineFrames
    }

    func currentTimelineFrame(atHostTime hostTime: UInt64) -> AVAudioFramePosition? {
        return resolvedCurrentFrame(atHostTime: hostTime)
    }

    func configureTrackShift(beats: Int, bpm: Double) {
        trackShiftBeats = (index < 6) ? beats : 0
        trackShiftBPM = max(20.0, bpm)
        isPreparedAtFrameZero = false
    }

    func applyTrackShiftChange(
        beats: Int,
        bpm: Double,
        syncTargetHostTime: UInt64?,
        targetTimelineFrame: AVAudioFramePosition?,
        fallbackPausedFrame: AVAudioFramePosition? = nil
    ) {
        trackShiftBeats = (index < 6) ? beats : 0
        trackShiftBPM = max(20.0, bpm)
        isPreparedAtFrameZero = false

        if let hostTime = syncTargetHostTime,
           let targetFrame = targetTimelineFrame,
           let eng = player.engine,
           eng.isRunning,
           stereoBuffer != nil {
            invalidateScheduleToken()
            player.stop()
            plannedPlayHostTime = 0
            plannedPlayTimelineFrame = 0
            pendingResumeFrame = nil
            pausedFrame = nil
            hasReachedPlaybackEnd = false
            schedulePlayback(fromTimelineFrame: targetFrame)
            if !hasReachedPlaybackEnd {
                isPreparedAtFrameZero = false
                plannedPlayHostTime = hostTime
                plannedPlayTimelineFrame = scheduledOffsetFrames
                setPlaybackActive(true)
                player.play(at: AVAudioTime(hostTime: hostTime))
            }
            return
        }

        if let pausedPos = pausedFrame ?? fallbackPausedFrame {
            pausedFrame = pausedPos
            hasReachedPlaybackEnd = false
            return
        }

        invalidateScheduleToken()
        player.stop()
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        pendingResumeFrame = nil
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false

        if stereoBuffer != nil {
            schedulePlayback()
        }
    }

    func applyLoopChange(
        isLooping: Bool,
        syncTargetHostTime: UInt64?,
        targetTimelineFrame: AVAudioFramePosition?,
        fallbackPausedFrame: AVAudioFramePosition? = nil
    ) {
        self.isLooping = (index < 6) ? isLooping : false
        isPreparedAtFrameZero = false

        if let hostTime = syncTargetHostTime,
           let targetFrame = targetTimelineFrame,
           let eng = player.engine,
           eng.isRunning,
           stereoBuffer != nil {
            invalidateScheduleToken()
            player.stop()
            plannedPlayHostTime = 0
            plannedPlayTimelineFrame = 0
            pendingResumeFrame = nil
            pausedFrame = nil
            hasReachedPlaybackEnd = false
            schedulePlayback(fromTimelineFrame: targetFrame)
            if !hasReachedPlaybackEnd {
                isPreparedAtFrameZero = false
                plannedPlayHostTime = hostTime
                plannedPlayTimelineFrame = scheduledOffsetFrames
                setPlaybackActive(true)
                player.play(at: AVAudioTime(hostTime: hostTime))
            }
            return
        }

        if let pausedPos = pausedFrame ?? fallbackPausedFrame {
            let totalTL = totalTimelineFramesCount
            if self.isLooping && totalTL > 0 {
                pausedFrame = pausedPos
                hasReachedPlaybackEnd = false
            } else if totalTL > 0 && pausedPos < totalTL {
                pausedFrame = pausedPos
                hasReachedPlaybackEnd = false
            } else {
                pausedFrame = nil
                hasReachedPlaybackEnd = (stereoBuffer != nil)
            }
            return
        }

        invalidateScheduleToken()
        player.stop()
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        pendingResumeFrame = nil
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false

        if stereoBuffer != nil {
            schedulePlayback()
        }
    }

    func setTrimStartSeconds(_ seconds: Double) {
        let clampedSeconds = max(0.0, seconds)
        let sampleRate = stereoBuffer?.format.sampleRate ?? Self.targetFormat.sampleRate
        let targetFrame = max(0, AVAudioFramePosition((clampedSeconds * sampleRate).rounded()))

        invalidateScheduleToken()
        player.stop()
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        pendingResumeFrame = nil
        pausedFrame = nil
        trimStartFrame = targetFrame
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false
        isPreparedAtFrameZero = false

        if stereoBuffer != nil {
            schedulePlayback()
        }
    }

    func clearAudio() {
        invalidateScheduleToken()
        player.stop()
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        let oldBuffer = stereoBuffer
        currentFile = nil
        stereoBuffer = nil
        loadedFileModificationDate = nil
        loadedFileSize = nil
        pendingResumeFrame = nil
        pausedFrame = nil
        trimStartFrame = 0
        trackShiftBeats = 0
        isLooping = false
        isUsingFrozenAudio = false
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false
        isPreparedAtFrameZero = false
        displayName = roleName
        releaseBufferAsynchronously(oldBuffer)
    }

    func installDecodedAudio(
        file: AVAudioFile,
        buffer: AVAudioPCMBuffer,
        loop: Bool = false,
        autoPlay: Bool = false,
        initialTrimSeconds: Double = 0.0,
        isFrozen: Bool = false
    ) {
        invalidateScheduleToken()
        player.stop()
        let oldBuffer = (stereoBuffer !== buffer) ? stereoBuffer : nil
        pendingResumeFrame = nil
        pausedFrame = nil
        let sampleRate = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : Self.targetFormat.sampleRate
        let clampedTrim = max(0.0, initialTrimSeconds)
        trimStartFrame = max(0, AVAudioFramePosition((clampedTrim * sampleRate).rounded()))
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false
        isPreparedAtFrameZero = false
        self.isLooping = loop
        self.isUsingFrozenAudio = isFrozen
        self.currentFile = file
        self.stereoBuffer = buffer
        let fp = Self.fileFingerprint(for: file.url)
        self.loadedFileModificationDate = fp.modDate
        self.loadedFileSize = fp.size
        if index < 6 {
            let baseName = file.url.deletingPathExtension().lastPathComponent
            self.displayName = baseName.isEmpty ? roleName : baseName
        }

        schedulePlayback()

        if autoPlay,
           !hasReachedPlaybackEnd,
           totalTimelineFramesCount > 0,
           let eng = player.engine,
           ensureEngineReady(eng) {
            isPreparedAtFrameZero = false
            setPlaybackActive(true)
            player.play()
        }

        releaseBufferAsynchronously(oldBuffer)
    }

    func loadFile(
        url: URL,
        loop: Bool = false,
        autoPlay: Bool = true,
        initialTrimSeconds: Double = 0.0,
        skipNormalization: Bool = false,
        isFrozen: Bool = false
    ) {
        invalidateScheduleToken()
        player.stop()
        pendingResumeFrame = nil
        pausedFrame = nil
        trimStartFrame = 0
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false
        isPreparedAtFrameZero = false
        self.isLooping = loop
        self.stereoBuffer = nil

        guard let decoded = Self.decodeStereoBuffer(
            from: url,
            channelIndex: index,
            skipNormalization: skipNormalization
        ) else {
            return
        }

        installDecodedAudio(
            file: decoded.file,
            buffer: decoded.buffer,
            loop: loop,
            autoPlay: autoPlay,
            initialTrimSeconds: initialTrimSeconds,
            isFrozen: isFrozen
        )
    }

    // MARK: - Playback Position Preservation

    private func resolvedCurrentFrame(atHostTime hostTime: UInt64) -> AVAudioFramePosition? {
        guard let buffer = stereoBuffer,
              buffer.frameLength > 0,
              player.isPlaying else {
            return nil
        }

        let geom = timelineGeometry(for: buffer)
        let totalFrames = geom.totalTimelineFrames
        guard totalFrames > 0 else {
            return nil
        }

        let defaultRate = buffer.format.sampleRate > 0
            ? buffer.format.sampleRate
            : Self.targetFormat.sampleRate

        let absoluteFrame: AVAudioFramePosition
        if let renderTime = player.lastRenderTime,
           renderTime.isHostTimeValid,
           let playerTime = player.playerTime(forNodeTime: renderTime),
           playerTime.isSampleTimeValid,
           (plannedPlayHostTime == 0 || renderTime.hostTime >= plannedPlayHostTime),
           playerTime.sampleTime >= 0 {
            let rate = playerTime.sampleRate > 0 ? playerTime.sampleRate : defaultRate
            let frameAtRender = Double(scheduledOffsetFrames) + Double(playerTime.sampleTime)
            let deltaSec: Double
            if hostTime >= renderTime.hostTime {
                deltaSec = HostTimeClock.nanoseconds(from: renderTime.hostTime, to: hostTime) / 1_000_000_000.0
            } else {
                deltaSec = -HostTimeClock.nanoseconds(from: hostTime, to: renderTime.hostTime) / 1_000_000_000.0
            }
            absoluteFrame = max(0, AVAudioFramePosition((frameAtRender + deltaSec * rate).rounded()))
        } else if plannedPlayHostTime != 0 {
            let deltaSec: Double
            if hostTime >= plannedPlayHostTime {
                deltaSec = HostTimeClock.nanoseconds(from: plannedPlayHostTime, to: hostTime) / 1_000_000_000.0
            } else {
                deltaSec = -HostTimeClock.nanoseconds(from: hostTime, to: plannedPlayHostTime) / 1_000_000_000.0
            }
            absoluteFrame = max(0, plannedPlayTimelineFrame + AVAudioFramePosition((deltaSec * defaultRate).rounded()))
        } else {
            absoluteFrame = scheduledOffsetFrames
        }

        if isLooping {
            if absoluteFrame < totalFrames {
                return max(0, absoluteFrame)
            }
            let loopSpan = max(1, geom.sourceAvailableFrames)
            let intoLoop = (absoluteFrame - geom.leadingSilenceFrames) % loopSpan
            return geom.leadingSilenceFrames + max(0, intoLoop)
        } else {
            guard absoluteFrame < totalFrames else {
                return nil
            }
            return max(0, absoluteFrame)
        }
    }

    /// Mette in pausa il canale salvando il frame corrente per un ripristino sincronizzato.
    func pausePlayback(atHostTime hostTime: UInt64) {
        if let frame = resolvedCurrentFrame(atHostTime: hostTime) {
            pausedFrame = frame
            hasReachedPlaybackEnd = false
        } else if !isLooping && !isPlaybackActive {
            hasReachedPlaybackEnd = true
        }
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        invalidateScheduleToken()
        player.stop()
    }

    func prepareResumeFromPause() -> Bool {
        guard let buffer = stereoBuffer,
              buffer.frameLength > 0,
              !hasReachedPlaybackEnd,
              let eng = player.engine,
              eng.isRunning else {
            return false
        }

        let totalTL = totalTimelineFramesCount
        let targetFrame = max(0, pausedFrame ?? 0)
        pausedFrame = nil
        if !isLooping && (totalTL <= 0 || targetFrame >= totalTL) {
            hasReachedPlaybackEnd = true
            return false
        }
        invalidateScheduleToken()
        player.stop()
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        schedulePlayback(fromTimelineFrame: targetFrame)
        return !hasReachedPlaybackEnd
    }

    func clearPausedPosition() {
        pausedFrame = nil
        pendingResumeFrame = nil
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        scheduledOffsetFrames = 0
        hasReachedPlaybackEnd = false
        invalidateScheduleToken()
        player.stop()
    }

    /// Imposta la posizione di ripartenza (FFWD / RWND). Va chiamato a player fermo:
    /// al prossimo play il canale riparte da questo frame della timeline
    /// (i canali in loop vengono riportati dentro il loop da schedulePlayback).
    func setPausedTimelineFrame(_ frame: AVAudioFramePosition) {
        guard let buffer = stereoBuffer, buffer.frameLength > 0 else { return }
        pausedFrame = max(0, frame)
        pendingResumeFrame = nil
        hasReachedPlaybackEnd = false
        isPreparedAtFrameZero = false
    }

    /// Salva la posizione di tutti i player usando lo stesso riferimento temporale.
    /// Va chiamato prima di fermare l'AVAudioEngine.
    func pauseForGraphRebuild(atHostTime hostTime: UInt64) {
        pendingResumeFrame = resolvedCurrentFrame(atHostTime: hostTime)
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0
        invalidateScheduleToken()
        player.pause()
    }

    /// Prepara il buffer dalla posizione salvata senza avviare il player.
    /// Restituisce true se il canale è pronto per la ripartenza.
    func prepareResumeAfterGraphRebuild() -> Bool {
        guard let buffer = stereoBuffer,
              buffer.frameLength > 0,
              let eng = player.engine,
              eng.isRunning,
              let resumeFrame = pendingResumeFrame else {
            return false
        }

        let totalTL = totalTimelineFramesCount
        if !isLooping && (totalTL <= 0 || resumeFrame >= totalTL) {
            pendingResumeFrame = nil
            hasReachedPlaybackEnd = true
            return false
        }

        invalidateScheduleToken()
        player.stop()
        plannedPlayHostTime = 0
        plannedPlayTimelineFrame = 0

        schedulePlayback(fromTimelineFrame: resumeFrame)

        pendingResumeFrame = nil

        print("[AUDIO] CH \(index + 1): preparato dal frame timeline \(resumeFrame)")

        return !hasReachedPlaybackEnd
    }

    /// Avvia il player a un istante host condiviso con gli altri canali.
    func resumeAfterGraphRebuild(atHostTime hostTime: UInt64) {
        guard let eng = player.engine,
              eng.isRunning else {
            return
        }

        isPreparedAtFrameZero = false
        hasReachedPlaybackEnd = false
        plannedPlayHostTime = hostTime
        plannedPlayTimelineFrame = scheduledOffsetFrames
        setPlaybackActive(true)
        player.play(at: AVAudioTime(hostTime: hostTime))

        print("[AUDIO] CH \(index + 1): ripartenza sincronizzata")
    }

    private func makeSilenceBuffer(
        frameCount: AVAudioFramePosition,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard frameCount > 0,
              let count = AVAudioFrameCount(exactly: frameCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channelData = buffer.floatChannelData else {
            return nil
        }

        let byteCount = Int(count) * MemoryLayout<Float>.size
        let channelCount = Int(format.channelCount)
        for ch in 0..<channelCount {
            memset(channelData[ch], 0, byteCount)
        }
        buffer.frameLength = count
        return buffer
    }

    /// Crea uno slice con i soli frame residui dalla posizione salvata fino alla fine del brano,
    /// evitando di duplicare l'intero buffer in RAM.
    private func makeTailBuffer(
        startingAt frame: AVAudioFramePosition
    ) -> AVAudioPCMBuffer? {
        guard let source = stereoBuffer,
              let sourceChannels = source.floatChannelData else {
            return nil
        }

        let totalFrames = Int(source.frameLength)
        guard totalFrames > 0 else { return nil }

        let startFrame = min(
            totalFrames - 1,
            max(0, Int(frame))
        )

        let tailFrames = totalFrames - startFrame
        guard tailFrames > 0 else { return nil }

        guard let tailBuffer = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: AVAudioFrameCount(tailFrames)
        ),
        let destinationChannels = tailBuffer.floatChannelData else {
            return nil
        }

        let channelCount = Int(source.format.channelCount)
        let byteCount = tailFrames * MemoryLayout<Float>.size

        for channel in 0..<channelCount {
            memcpy(
                destinationChannels[channel],
                sourceChannels[channel].advanced(by: startFrame),
                byteCount
            )
        }

        tailBuffer.frameLength = AVAudioFrameCount(tailFrames)
        return tailBuffer
    }

    // MARK: - Playback
    // Prepara il player senza avviarlo.
    func prepareForSynchronizedStart() -> Bool {
        guard let buffer = stereoBuffer,
              buffer.frameLength > 0,
              totalTimelineFramesCount > 0,
              let eng = player.engine,
              eng.isRunning else {
            return false
        }

        pausedFrame = nil
        hasReachedPlaybackEnd = false
        scheduledOffsetFrames = 0

        if isPreparedAtFrameZero && !player.isPlaying {
            return true
        }

        invalidateScheduleToken()
        player.stop()
        schedulePlayback()

        return !hasReachedPlaybackEnd
    }

    // Avvia il player usando il riferimento temporale condiviso.
    func startAtHostTime(_ hostTime: UInt64) {
        guard let eng = player.engine,
            eng.isRunning else {
            return
        }

        isPreparedAtFrameZero = false
        hasReachedPlaybackEnd = false
        plannedPlayHostTime = hostTime
        plannedPlayTimelineFrame = scheduledOffsetFrames
        setPlaybackActive(true)
        player.play(at: AVAudioTime(hostTime: hostTime))
    }

    func restart() {
        guard stereoBuffer != nil else {
            print("[AUDIO SKIP] CH \(index + 1): nessun buffer.")
            return
        }

        guard let eng = player.engine, eng.isRunning else {
            print("[AUDIO ERROR] CH \(index + 1): engine non pronto.")
            return
        }

        let playerToEQ = eng.outputConnectionPoints(
            for: player,
            outputBus: 0
        ).contains { $0.node === eqNode }

        let expectedEQTarget: AVAudioNode = (preInsertFXNode != nil) ? preInsertInputAdapter : muteGateMixer
        let eqToNext = eng.outputConnectionPoints(
            for: eqNode,
            outputBus: 0
        ).contains { $0.node === expectedEQTarget }

        print("""
        [AUDIO DEBUG] CH \(index + 1)
          Engine running: \(eng.isRunning)
          Player attached: \(player.engine === eng)
          EQ attached: \(eqNode.engine === eng)
          Pre-Insert attached: \(preInsertFXNode?.engine === eng)
          Mute attached: \(muteGateMixer.engine === eng)
          Insert Pad attached: \(insertFXNode?.engine === eng)
          Player -> EQ: \(playerToEQ)
          EQ -> Next: \(eqToNext)
        """)

        guard playerToEQ && eqToNext else {
            print("[AUDIO ERROR] CH \(index + 1): routing iniziale non valido.")
            return
        }

        hasReachedPlaybackEnd = false
        invalidateScheduleToken()
        player.stop()

        print("[AUDIO DEBUG] CH \(index + 1): scheduling...")
        schedulePlayback()

        if hasReachedPlaybackEnd {
            print("[AUDIO DEBUG] CH \(index + 1): nessun frame utile oltre shift/trim.")
            return
        }

        print("[AUDIO DEBUG] CH \(index + 1): buffer rischedulato.")
        print("[AUDIO DEBUG] CH \(index + 1): play...")

        isPreparedAtFrameZero = false
        setPlaybackActive(true)
        player.play()

        print("[AUDIO DEBUG] CH \(index + 1): play completato.")
    }

    private func schedulePlayback(fromTimelineFrame frame: AVAudioFramePosition? = nil) {
        guard let buffer = stereoBuffer else { return }

        scheduleStateLock.lock()
        activeScheduleToken &+= 1
        let token = activeScheduleToken
        playbackActiveFlag = false
        scheduleStateLock.unlock()

        let geom = timelineGeometry(for: buffer)
        guard geom.sourceAvailableFrames > 0,
              geom.totalTimelineFrames > 0 else {
            scheduledOffsetFrames = geom.totalTimelineFrames
            hasReachedPlaybackEnd = true
            isPreparedAtFrameZero = false
            return
        }

        var startTimelineFrame = max(0, frame ?? 0)
        if startTimelineFrame >= geom.totalTimelineFrames {
            if isLooping {
                let loopSpan = max(1, geom.sourceAvailableFrames)
                let intoLoop = (startTimelineFrame - geom.leadingSilenceFrames) % loopSpan
                startTimelineFrame = geom.leadingSilenceFrames + max(0, intoLoop)
            } else {
                scheduledOffsetFrames = geom.totalTimelineFrames
                hasReachedPlaybackEnd = true
                isPreparedAtFrameZero = false
                return
            }
        }

        let makeCompletionHandler: () -> ((AVAudioPlayerNodeCompletionCallbackType) -> Void) = { [weak self] in
            return { _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.scheduleStateLock.lock()
                    let isCurrentCandidate = (self.activeScheduleToken == token && self.playbackActiveFlag)
                    self.scheduleStateLock.unlock()
                    guard isCurrentCandidate else { return }

                    // .dataPlayedBack scatta anche quando il player viene fermato
                    // (engine fermato/riconfigurato, stop interno), non solo a
                    // fine brano. Se siamo lontani dalla fine non è un vero
                    // "fine traccia": prima fermava TUTTA la riproduzione.
                    if self.isSpuriousPlaybackCompletion() {
                        return
                    }

                    self.scheduleStateLock.lock()
                    let isCurrent = (self.activeScheduleToken == token && self.playbackActiveFlag)
                    if isCurrent {
                        self.playbackActiveFlag = false
                    }
                    self.scheduleStateLock.unlock()

                    guard isCurrent else { return }
                    PerfLogger.shared.log("[PLAYBACK] CH\(self.index + 1): fine traccia")
                    self.hasReachedPlaybackEnd = true
                    self.onPlaybackReachedEnd?()
                }
            }
        }

        guard let loopBodyBuffer: AVAudioPCMBuffer = (geom.sourceStartBaseFrame > 0)
            ? makeTailBuffer(startingAt: geom.sourceStartBaseFrame)
            : buffer else {
            scheduledOffsetFrames = geom.totalTimelineFrames
            hasReachedPlaybackEnd = true
            isPreparedAtFrameZero = false
            return
        }

        scheduledOffsetFrames = startTimelineFrame

        if startTimelineFrame < geom.leadingSilenceFrames {
            let silenceFrames = geom.leadingSilenceFrames - startTimelineFrame
            guard let silenceBuffer = makeSilenceBuffer(
                frameCount: silenceFrames,
                format: buffer.format
            ) else {
                scheduledOffsetFrames = geom.totalTimelineFrames
                hasReachedPlaybackEnd = true
                isPreparedAtFrameZero = false
                return
            }

            player.scheduleBuffer(
                silenceBuffer,
                at: nil,
                options: [],
                completionHandler: nil
            )

            if isLooping {
                player.scheduleBuffer(
                    loopBodyBuffer,
                    at: nil,
                    options: .loops,
                    completionHandler: nil
                )
            } else {
                player.scheduleBuffer(
                    loopBodyBuffer,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack,
                    completionHandler: makeCompletionHandler()
                )
            }

            if frame == nil || startTimelineFrame == 0 {
                isPreparedAtFrameZero = true
            }
            return
        }

        let audioOffset = startTimelineFrame - geom.leadingSilenceFrames
        let sourceReadFrame = geom.sourceStartBaseFrame + audioOffset
        let totalSourceFrames = AVAudioFramePosition(buffer.frameLength)
        guard sourceReadFrame < totalSourceFrames else {
            scheduledOffsetFrames = geom.totalTimelineFrames
            hasReachedPlaybackEnd = true
            isPreparedAtFrameZero = false
            return
        }

        if sourceReadFrame > geom.sourceStartBaseFrame,
           let tailBuffer = makeTailBuffer(startingAt: sourceReadFrame) {
            if isLooping {
                player.scheduleBuffer(
                    tailBuffer,
                    at: nil,
                    options: [],
                    completionHandler: nil
                )
                player.scheduleBuffer(
                    loopBodyBuffer,
                    at: nil,
                    options: .loops,
                    completionHandler: nil
                )
            } else {
                player.scheduleBuffer(
                    tailBuffer,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack,
                    completionHandler: makeCompletionHandler()
                )
            }

            if frame == nil || startTimelineFrame == 0 {
                isPreparedAtFrameZero = true
            }
        } else {
            if isLooping {
                player.scheduleBuffer(
                    loopBodyBuffer,
                    at: nil,
                    options: .loops,
                    completionHandler: nil
                )
            } else {
                player.scheduleBuffer(
                    loopBodyBuffer,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack,
                    completionHandler: makeCompletionHandler()
                )
            }

            if frame == nil || startTimelineFrame == 0 {
                isPreparedAtFrameZero = true
            }
        }
    }
}

/// Legge la generazione corrente della rampa di mute da un thread in background
/// senza trattenere il canale.
/// Legge la generazione corrente della micro-rampa del fader da un
/// riferimento debole allo strip.
private final class FaderRampGenerationBox {
    private weak var owner: AudioChannelStrip?

    init(owner: AudioChannelStrip) {
        self.owner = owner
    }

    func currentGeneration() -> UInt64? {
        owner?.currentFaderRampGeneration()
    }
}

private final class MuteRampGenerationBox {
    private weak var owner: AudioChannelStrip?

    init(owner: AudioChannelStrip) {
        self.owner = owner
    }

    func currentGeneration() -> UInt64? {
        owner?.currentMuteRampGeneration()
    }
}

/// Legge la generazione corrente della rampa del gate del filtro da un
/// thread in background senza trattenere il canale.
private final class FilterGateGenerationBox {
    private weak var owner: AudioChannelStrip?

    init(owner: AudioChannelStrip) {
        self.owner = owner
    }

    func currentGeneration() -> UInt64? {
        owner?.currentFilterGateRampGeneration()
    }
}

/// Legge la generazione corrente del crossfade dell'Insert Pad da un thread
/// in background senza trattenere il canale.
private final class InsertFadeGenerationBox {
    private weak var owner: AudioChannelStrip?

    init(owner: AudioChannelStrip) {
        self.owner = owner
    }

    func currentGeneration() -> UInt64? {
        owner?.currentInsertFadeGeneration()
    }
}
