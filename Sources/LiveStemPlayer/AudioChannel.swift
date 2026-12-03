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

        let levelChanged =
            abs(model.levelDB - smoothedDB) >= 0.25 ||
            (smoothedDB == -60.0 && model.levelDB != -60.0)
        let peakChanged =
            abs(model.peak2sDB - max2s) >= 0.15 ||
            (max2s == -60.0 && model.peak2sDB != -60.0)

        if levelChanged {
            model.levelDB = smoothedDB
        }
        if peakChanged {
            model.peak2sDB = max2s
        }
    }
}

class AudioChannelStrip: ObservableObject, Identifiable {
    let index: Int
    let roleName: String
    @Published var displayName: String

    let player = AVAudioPlayerNode()
    let eqNode = AVAudioUnitEQ(numberOfBands: 4)

    // Mandate indipendenti, Insert FX seriale e fader post-mute
    let insertInputAdapter = AVAudioMixerNode()
    let insertOutputAdapter = AVAudioMixerNode()
    var insertFXNode: AVAudioUnit?
    var insertInputFormat: AVAudioFormat?
    var insertOutputFormat: AVAudioFormat?
    @Published var insertPluginName: String?
    @Published var insertPluginError: String?
    var insertLoadRequestID = UUID()

    let faderMixerNode = AVAudioMixerNode() // Volume post-mute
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
        didSet { updateOutputVolume() }
    }

    @Published var isMuted: Bool = false {
        didSet {
            updateMuteGateVolume()
        }
    }

    // INSERT FX seriale (post-mute, pre-fader e pre-AUX)
    @Published var isInsertActive: Bool = false {
        didSet {
            applyInsertBypassState()
        }
    }

    // Controlli EQ
    @Published var gainValue: Double = 0.0 {
        didSet { applyEQSettings() }
    }

    @Published var highValue: Double = 0.0 {
        didSet { applyEQSettings() }
    }

    @Published var midValue: Double = 0.0 {
        didSet { applyEQSettings() }
    }

    @Published var lowValue: Double = 0.0 {
        didSet { applyEQSettings() }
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
                aux1SendNode.outputVolume = Float(
                    min(100.0, max(0.0, aux1Value)) / 100.0
                )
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
                aux2SendNode.outputVolume = Float(
                    min(100.0, max(0.0, aux2Value)) / 100.0
                )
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

    func setFaderFromMIDI(_ value: Float) {
        isApplyingMIDIUpdate = true
        faderVolume = value
        isApplyingMIDIUpdate = false
    }

    func setAux1FromMIDI(_ value: Double) {
        isApplyingMIDIUpdate = true
        aux1Value = value
        isApplyingMIDIUpdate = false
    }

    func setAux2FromMIDI(_ value: Double) {
        isApplyingMIDIUpdate = true
        aux2Value = value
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

    private func updateMuteGateVolume() {
        let targetVolume: Float = (isMuted || isFilterClosed) ? 0.0 : 1.0
        guard appliedMuteGateVolume != targetVolume else { return }
        appliedMuteGateVolume = targetVolume
        muteGateMixer.outputVolume = targetVolume
    }

    private func updateOutputVolume() {
        player.volume = 1.0
        faderMixerNode.outputVolume = faderVolume
    }

    func applyInsertBypassState() {
        insertFXNode?.auAudioUnit.shouldBypassEffect = !isInsertActive
    }

    func syncAudioNodeVolumes() {
        player.volume = 1.0
        appliedMuteGateVolume = -1.0
        updateMuteGateVolume()
        insertInputAdapter.outputVolume = 1.0
        insertOutputAdapter.outputVolume = 1.0
        applyInsertBypassState()
        faderMixerNode.outputVolume = faderVolume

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

    // MARK: - dB Metering (Post-EQ, Lock-Free Audio Tap -> Main Timer)

    func installMeterTap() {
        guard !isMeterTapInstalled, eqNode.engine != nil else {
            return
        }

        let accumulator = meterAccumulator
        let glitchTracker = tapGlitchTracker
        glitchTracker.resetTiming()

        eqNode.installTap(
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

        isMeterTapInstalled = true
    }

    func removeMeterTap() {
        guard isMeterTapInstalled else { return }
        eqNode.removeTap(onBus: 0)
        isMeterTapInstalled = false
        meterAccumulator.resetPending()
        tapGlitchTracker.resetTiming()
    }

    func updateMeterSnapshot(now: CFAbsoluteTime) {
        meterAccumulator.updateSnapshot(now: now)
        tapGlitchTracker.flushAndLogIfNeeded()
    }

    // MARK: - EQ

    private func setupEQBands() {
        eqNode.bypass = false
        eqNode.globalGain = 0.0

        let low = eqNode.bands[0]
        low.filterType = .lowShelf
        low.frequency = 80.0
        low.gain = 0.0
        low.bypass = false

        let mid = eqNode.bands[1]
        mid.filterType = .parametric
        mid.frequency = 1000.0
        mid.bandwidth = 1.0
        mid.gain = 0.0
        mid.bypass = false

        let high = eqNode.bands[2]
        high.filterType = .highShelf
        high.frequency = 8000.0
        high.gain = 0.0
        high.bypass = false

        // Quarta banda riservata al Filter
        eqNode.bands[3].bypass = true
        appliedFilterBypass = true
        appliedFilterType = nil
        appliedFilterBandwidth = -1.0

        applyEQSettings()
    }

    func applyEQSettings() {
        eqNode.bands[0].gain = Float(lowValue)
        eqNode.bands[1].gain = Float(midValue)
        eqNode.bands[2].gain = Float(highValue)

        // Unity gain a 0 dB sul Gain knob (senza attenuazione fissa di -12 dB).
        eqNode.globalGain = Float(gainValue)
    }

    // MARK: - Filter

    func applyFilter() {
        guard eqNode.bands.count > 3 else { return }

        let startTicks = HostTimeClock.nowTicks()
        let filterBand = eqNode.bands[3]
        let val = min(100.0, max(0.0, filterValue))
        let newMode: FilterLogMode
        var resolvedFreq: Float = 0.0

        if abs(val - 50.0) < 0.5 {
            newMode = .bypass
            if !appliedFilterBypass {
                filterBand.bypass = true
                appliedFilterBypass = true
            }
            updateMuteGateVolume()
        } else {
            if appliedFilterBypass {
                filterBand.bypass = false
                appliedFilterBypass = false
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

            updateMuteGateVolume()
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
        channelIndex: Int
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

                guard let finalFile = openedFile else { return nil }
                return (finalFile, directBuffer)
            }

            // Per file PCM con sample rate / canali diversi dal target, normalizza su disco prima della conversione (una volta sola).
            let normalizedOnDisk: Bool
            if isWritablePCMFile(url) {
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
            if !normalizedOnDisk {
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
        initialTrimSeconds: Double = 0.0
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
        initialTrimSeconds: Double = 0.0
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
            channelIndex: index
        ) else {
            return
        }

        installDecodedAudio(
            file: decoded.file,
            buffer: decoded.buffer,
            loop: loop,
            autoPlay: autoPlay,
            initialTrimSeconds: initialTrimSeconds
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

        let eqToMute = eng.outputConnectionPoints(
            for: eqNode,
            outputBus: 0
        ).contains { $0.node === muteGateMixer }

        print("""
        [AUDIO DEBUG] CH \(index + 1)
          Engine running: \(eng.isRunning)
          Player attached: \(player.engine === eng)
          EQ attached: \(eqNode.engine === eng)
          Mute attached: \(muteGateMixer.engine === eng)
          Insert plugin attached: \(insertFXNode?.engine === eng)
          Player -> EQ: \(playerToEQ)
          EQ -> Mute: \(eqToMute)
        """)

        guard playerToEQ && eqToMute else {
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
                    let isCurrent = (self.activeScheduleToken == token && self.playbackActiveFlag)
                    if isCurrent {
                        self.playbackActiveFlag = false
                    }
                    self.scheduleStateLock.unlock()

                    guard isCurrent else { return }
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