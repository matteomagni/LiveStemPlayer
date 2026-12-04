import Foundation
import AVFoundation
import CoreAudio
import Darwin

// MARK: - High-Resolution Host Clock

enum HostTimeClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    @inline(__always)
    static func nowTicks() -> UInt64 {
        mach_absolute_time()
    }

    @inline(__always)
    static func nanoseconds(from startTicks: UInt64, to endTicks: UInt64 = mach_absolute_time()) -> Double {
        guard endTicks >= startTicks else { return 0.0 }
        let delta = endTicks - startTicks
        return Double(delta) * Double(timebase.numer) / Double(timebase.denom)
    }

    @inline(__always)
    static func microseconds(from startTicks: UInt64, to endTicks: UInt64 = mach_absolute_time()) -> Double {
        nanoseconds(from: startTicks, to: endTicks) / 1_000.0
    }

    @inline(__always)
    static func milliseconds(from startTicks: UInt64, to endTicks: UInt64 = mach_absolute_time()) -> Double {
        nanoseconds(from: startTicks, to: endTicks) / 1_000_000.0
    }
}

// MARK: - Lock-Free Atomic Int32 Helper (macOS 10.15 Safe)

final class AtomicInt32Box {
    private let ptr: UnsafeMutablePointer<Int32>

    init(_ initialValue: Int32 = 0) {
        ptr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        ptr.initialize(to: initialValue)
    }

    deinit {
        ptr.deinitialize(count: 1)
        ptr.deallocate()
    }

    @inline(__always)
    func load() -> Int32 {
        OSAtomicAdd32Barrier(0, ptr)
    }

    @inline(__always)
    func store(_ newValue: Int32) {
        while true {
            let current = load()
            if current == newValue { return }
            if OSAtomicCompareAndSwap32Barrier(current, newValue, ptr) {
                return
            }
        }
    }

    @inline(__always)
    func increment() {
        OSAtomicIncrement32Barrier(ptr)
    }

    @inline(__always)
    func add(_ delta: Int32) {
        OSAtomicAdd32Barrier(delta, ptr)
    }

    @inline(__always)
    func updateMax(_ candidate: Int32) {
        while true {
            let current = load()
            if candidate <= current { return }
            if OSAtomicCompareAndSwap32Barrier(current, candidate, ptr) {
                return
            }
        }
    }

    @inline(__always)
    func exchangeZero() -> Int32 {
        while true {
            let current = load()
            if current == 0 { return 0 }
            if OSAtomicCompareAndSwap32Barrier(current, 0, ptr) {
                return current
            }
        }
    }
}

// MARK: - Diagnostics Switch (Debug vs Release)

/// Interruttore unico della diagnostica (watchdog LAG MAIN, LAG TIMER/MIDI/AUX2,
/// GLITCH COREAUDIO/FEEDBACK/tap, log di stato come MIDI IN o STARTUP FX).
/// - Debug: sempre attiva, come prima.
/// - Release: spenta, nessun thread watchdog, nessun listener CoreAudio di
///   diagnostica, nessun file di log e nessuna stringa formattata.
///   Si riaccende per una sessione lanciando l'app con LSP_DIAGNOSTICS=1.
/// Gli errori e gli avvisi (righe con ERROR/ERRORE/WARN/UNSUPPORTED) vengono
/// stampati sempre, anche in Release.
enum Diagnostics {
    #if DEBUG
    static let isEnabled = true
    #else
    static let isEnabled = ProcessInfo.processInfo.environment["LSP_DIAGNOSTICS"] == "1"
    #endif

    private static let alwaysPrintedMarkers = ["ERROR", "ERRORE", "WARN", "UNSUPPORTED"]

    @inline(__always)
    static func shouldPrint(_ items: [Any]) -> Bool {
        if isEnabled { return true }
        guard let first = items.first else { return false }
        let text = (first as? String) ?? String(describing: first)
        let header = text.prefix(64)
        return alwaysPrintedMarkers.contains { header.contains($0) }
    }
}

/// Sostituisce `Swift.print` dentro questo modulo: in Debug stampa tutto come
/// prima; in Release lascia passare solo errori e avvisi, cosi' i log di stato
/// (MIDI IN, FX ON/OFF, AUDIO DEBUG, STARTUP FX, ...) non scrivono su stdout.
func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    guard Diagnostics.shouldPrint(items) else { return }
    let line = items.map { ($0 as? String) ?? String(describing: $0) }.joined(separator: separator)
    Swift.print(line, terminator: terminator)
}

// MARK: - Diagnostics Logger + Active Context

final class PerfLogger {
    static let shared = PerfLogger()

    private let writeQueue = DispatchQueue(
        label: "com.livestemplayer.perflog",
        qos: .utility
    )
    private let contextLock = NSLock()
    private var contextStack: [String] = []
    private let logFileURL: URL?
    private var logFileHandle: FileHandle?

    private init() {
        guard Diagnostics.isEnabled else {
            // Release: nessun file di log, nessuna riga di init.
            self.logFileURL = nil
            return
        }

        let fm = FileManager.default
        let resolvedURL: URL?
        if let logsDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs", isDirectory: true) {
            try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
            let candidate = logsDir.appendingPathComponent("LiveStemPlayer_diagnostics.log")
            if let attrs = try? fm.attributesOfItem(atPath: candidate.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 5 * 1024 * 1024 {
                try? "".write(to: candidate, atomically: true, encoding: .utf8)
            }
            resolvedURL = candidate
        } else {
            resolvedURL = nil
        }
        self.logFileURL = resolvedURL

        if let path = resolvedURL?.path {
            log("[PERF INIT] Diagnostica lag/glitch attiva. File log: \(path)")
        } else {
            log("[PERF INIT] Diagnostica lag/glitch attiva (solo console).")
        }
    }

    var currentContext: String {
        contextLock.lock()
        let top = contextStack.last ?? "idle"
        contextLock.unlock()
        return top
    }

    func pushContext(_ label: String) {
        contextLock.lock()
        contextStack.append(label)
        contextLock.unlock()
    }

    func popContext() {
        contextLock.lock()
        if !contextStack.isEmpty {
            contextStack.removeLast()
        }
        contextLock.unlock()
    }

    func withContext<T>(_ label: String, _ work: () throws -> T) rethrows -> T {
        pushContext(label)
        defer { popContext() }
        return try work()
    }

    private static func formattedTimestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var tmNow = tm()
        var seconds = tv.tv_sec
        localtime_r(&seconds, &tmNow)
        let millis = Int(tv.tv_usec / 1000)
        return String(
            format: "%02d:%02d:%02d.%03d",
            tmNow.tm_hour,
            tmNow.tm_min,
            tmNow.tm_sec,
            millis
        )
    }

    private func ensureLogFileHandle() -> FileHandle? {
        guard let fileURL = logFileURL else { return nil }
        if let handle = logFileHandle {
            return handle
        }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            handle.seekToEndOfFile()
            logFileHandle = handle
            return handle
        }
        return nil
    }

    /// `@autoclosure`: in Release il messaggio (String(format:), contesto, ...)
    /// non viene nemmeno costruito.
    func log(_ message: @autoclosure () -> String) {
        guard Diagnostics.isEnabled else { return }
        let line = "[\(Self.formattedTimestamp())] \(message())"

        writeQueue.async { [weak self] in
            Swift.print(line)

            guard let self = self,
                  let data = (line + "\n").data(using: .utf8),
                  let handle = self.ensureLogFileHandle() else {
                return
            }

            handle.write(data)
        }
    }
}

// MARK: - Main-Thread Stall Watchdog

final class MainThreadWatchdog {
    private let queue = DispatchQueue(
        label: "com.livestemplayer.mainwatchdog",
        qos: .userInteractive
    )
    private var timer: DispatchSourceTimer?
    private let stateLock = NSLock()
    private var pingInFlight = false
    private var pingSentTicks: UInt64 = 0
    private var reportedStage = 0

    // Campionamento automatico dello stack durante uno stallo lungo:
    // lancia /usr/bin/sample sul nostro processo e salva il report in
    // ~/Library/Logs. Il report mostra esattamente quale funzione tiene
    // occupato il main thread (SwiftUI, plugin AU, I/O, ...).
    private let sampleQueue = DispatchQueue(
        label: "com.livestemplayer.stallsampler",
        qos: .utility
    )
    private var lastSampleTicks: UInt64 = 0
    private var sampleCount = 0
    private var isSampling = false
    private static let maxSamplesPerSession = 6
    private static let minSampleSpacingMs = 20_000.0

    // ATTENZIONE: /usr/bin/sample sospende il processo mentre campiona e
    // simbolizza (su 10.15 con plugin Waves puo' durare decine di secondi,
    // audio compreso). Per questo e' disattivato di default: si abilita solo
    // per diagnosi con LSP_STALL_SAMPLE=1.
    private static let isStallSamplingEnabled =
        ProcessInfo.processInfo.environment["LSP_STALL_SAMPLE"] == "1"

    private func captureStallSampleIfAllowed() {
        guard Self.isStallSamplingEnabled else { return }
        let nowTicks = HostTimeClock.nowTicks()
        stateLock.lock()
        let spacingOK = lastSampleTicks == 0 ||
            HostTimeClock.milliseconds(from: lastSampleTicks, to: nowTicks) >= Self.minSampleSpacingMs
        guard !isSampling,
              spacingOK,
              sampleCount < Self.maxSamplesPerSession else {
            stateLock.unlock()
            return
        }
        isSampling = true
        sampleCount += 1
        lastSampleTicks = nowTicks
        stateLock.unlock()

        sampleQueue.async { [weak self] in
            defer {
                self?.stateLock.lock()
                self?.isSampling = false
                self?.stateLock.unlock()
            }

            let samplerPath = "/usr/bin/sample"
            guard FileManager.default.isExecutableFile(atPath: samplerPath),
                  let logsDir = FileManager.default
                    .urls(for: .libraryDirectory, in: .userDomainMask).first?
                    .appendingPathComponent("Logs", isDirectory: true) else {
                return
            }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let outURL = logsDir.appendingPathComponent(
                "LiveStemPlayer_stall_\(formatter.string(from: Date())).txt"
            )

            let process = Process()
            process.executableURL = URL(fileURLWithPath: samplerPath)
            process.arguments = [
                String(ProcessInfo.processInfo.processIdentifier),
                "2",
                "-mayDie",
                "-file",
                outURL.path
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
                process.waitUntilExit()
                PerfLogger.shared.log("[LAG MAIN] Stack del main thread salvato in: \(outURL.path)")
            } catch {
                PerfLogger.shared.log("[LAG MAIN] Impossibile campionare lo stallo: \(error.localizedDescription)")
            }
        }
    }

    func start() {
        stop()
        guard Diagnostics.isEnabled else { return }

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(
            deadline: .now() + .milliseconds(250),
            repeating: .milliseconds(40),
            leeway: .milliseconds(5)
        )
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = source
        source.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        stateLock.lock()
        pingInFlight = false
        reportedStage = 0
        stateLock.unlock()
    }

    private func tick() {
        let nowTicks = HostTimeClock.nowTicks()

        stateLock.lock()
        if pingInFlight {
            let elapsedMs = HostTimeClock.milliseconds(from: pingSentTicks, to: nowTicks)
            let context = PerfLogger.shared.currentContext

            if elapsedMs >= 1200.0 && reportedStage < 3 {
                reportedStage = 3
                stateLock.unlock()
                PerfLogger.shared.log(String(format: "[LAG MAIN] Main thread BLOCCATO da %.0f ms! (contesto: %@)", elapsedMs, context))
                captureStallSampleIfAllowed()
                return
            } else if elapsedMs >= 500.0 && reportedStage < 2 {
                reportedStage = 2
                stateLock.unlock()
                PerfLogger.shared.log(String(format: "[LAG MAIN] Main thread bloccato da %.0f ms (contesto: %@)", elapsedMs, context))
                return
            } else if elapsedMs >= 200.0 && reportedStage < 1 {
                reportedStage = 1
                stateLock.unlock()
                PerfLogger.shared.log(String(format: "[LAG MAIN] Stallo main thread >= %.0f ms (contesto: %@)", elapsedMs, context))
                return
            }

            stateLock.unlock()
            return
        }

        pingInFlight = true
        pingSentTicks = nowTicks
        reportedStage = 0
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let ackTicks = HostTimeClock.nowTicks()
            self.stateLock.lock()
            let sentTicks = self.pingSentTicks
            let stage = self.reportedStage
            self.pingInFlight = false
            self.reportedStage = 0
            self.stateLock.unlock()

            let elapsedMs = HostTimeClock.milliseconds(from: sentTicks, to: ackTicks)
            if stage > 0 || elapsedMs >= 150.0 {
                let context = PerfLogger.shared.currentContext
                PerfLogger.shared.log(String(format: "[LAG MAIN] Main thread sbloccato dopo %.1f ms (contesto: %@)", elapsedMs, context))
            }
        }
    }
}

// MARK: - CoreAudio Hardware & Overload Monitor

final class CoreAudioGlitchMonitor {
    private let listenerQueue = DispatchQueue(
        label: "com.livestemplayer.coreaudiomonitor",
        qos: .utility
    )

    private var monitoredDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var overloadListener: AudioObjectPropertyListenerBlock?
    private var overloadScope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput
    private var bufferSizeListener: AudioObjectPropertyListenerBlock?
    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    private var lastOverloadLogTicks: UInt64 = 0

    func start() {
        guard Diagnostics.isEnabled else { return }
        installDefaultOutputDeviceListener()
        attachToCurrentDefaultOutputDevice(logSummary: true)
    }

    func stop() {
        detachDeviceListeners()
        if let block = defaultDeviceListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMaster
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                listenerQueue,
                block
            )
            defaultDeviceListener = nil
        }
    }

    deinit {
        stop()
    }

    private func installDefaultOutputDeviceListener() {
        guard defaultDeviceListener == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMaster
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.attachToCurrentDefaultOutputDevice(logSummary: true)
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            listenerQueue,
            block
        )
        if status == noErr {
            defaultDeviceListener = block
        } else {
            PerfLogger.shared.log("[PERF AUDIO] Impossibile registrare listener default output device (status=\(status))")
        }
    }

    private func attachToCurrentDefaultOutputDevice(logSummary: Bool) {
        let deviceID = fetchDefaultOutputDevice()
        guard deviceID != kAudioObjectUnknown else {
            if logSummary {
                PerfLogger.shared.log("[AUDIO DEVICE] Nessun dispositivo output predefinito trovato.")
            }
            return
        }

        if deviceID != monitoredDeviceID {
            detachDeviceListeners()
            monitoredDeviceID = deviceID
            installDeviceListeners(on: deviceID)
        }

        if logSummary {
            logDeviceConfiguration(deviceID)
        }
    }

    private func fetchDefaultOutputDevice() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMaster
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private func installDeviceListeners(on deviceID: AudioDeviceID) {
        let overloadOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMaster
        )
        let overloadGlobalAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMaster
        )

        var chosenOverloadAddr: AudioObjectPropertyAddress?
        var tmpOut = overloadOutAddr
        var tmpGlobal = overloadGlobalAddr
        if AudioObjectHasProperty(deviceID, &tmpOut) {
            chosenOverloadAddr = overloadOutAddr
        } else if AudioObjectHasProperty(deviceID, &tmpGlobal) {
            chosenOverloadAddr = overloadGlobalAddr
        }

        if var addr = chosenOverloadAddr {
            overloadScope = addr.mScope
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self = self else { return }
                let now = HostTimeClock.nowTicks()
                let sinceLastMs = HostTimeClock.milliseconds(from: self.lastOverloadLogTicks, to: now)
                if self.lastOverloadLogTicks == 0 || sinceLastMs >= 150.0 {
                    self.lastOverloadLogTicks = now
                    let name = self.readDeviceName(deviceID)
                    let ctx = PerfLogger.shared.currentContext
                    PerfLogger.shared.log("[GLITCH COREAUDIO] Processor Overload (xrun/dropout HAL su '\(name)', contesto: \(ctx))!")
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            if status == noErr {
                overloadListener = block
            }
        }

        var bufAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMaster
        )
        if AudioObjectHasProperty(deviceID, &bufAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self = self else { return }
                self.logDeviceConfiguration(deviceID)
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &bufAddr, listenerQueue, block) == noErr {
                bufferSizeListener = block
            }
        }

        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMaster
        )
        if AudioObjectHasProperty(deviceID, &srAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self = self else { return }
                self.logDeviceConfiguration(deviceID)
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &srAddr, listenerQueue, block) == noErr {
                sampleRateListener = block
            }
        }
    }

    private func detachDeviceListeners() {
        let deviceID = monitoredDeviceID
        guard deviceID != kAudioObjectUnknown else { return }

        if let block = overloadListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDeviceProcessorOverload,
                mScope: overloadScope,
                mElement: kAudioObjectPropertyElementMaster
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            overloadListener = nil
        }

        if let block = bufferSizeListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMaster
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            bufferSizeListener = nil
        }

        if let block = sampleRateListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMaster
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            sampleRateListener = nil
        }

        monitoredDeviceID = kAudioObjectUnknown
    }

    private func readDeviceName(_ deviceID: AudioDeviceID) -> String {
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMaster
        )
        let status = withUnsafeMutablePointer(to: &nameRef) { ptr in
            AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, ptr)
        }
        if status == noErr, let str = nameRef?.takeRetainedValue() {
            return str as String
        }
        return "AudioDevice(\(deviceID))"
    }

    private func readUInt32Property(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMaster
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val)
        return status == noErr ? val : nil
    }

    private func readFloat64Property(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> Float64? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMaster
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var val: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val)
        return status == noErr ? val : nil
    }

    private func logDeviceConfiguration(_ deviceID: AudioDeviceID) {
        let name = readDeviceName(deviceID)
        let sampleRate = readFloat64Property(deviceID, selector: kAudioDevicePropertyNominalSampleRate, scope: kAudioDevicePropertyScopeOutput)
            ?? readFloat64Property(deviceID, selector: kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal)
            ?? 44100.0
        let bufferFrames = readUInt32Property(deviceID, selector: kAudioDevicePropertyBufferFrameSize, scope: kAudioDevicePropertyScopeOutput)
            ?? readUInt32Property(deviceID, selector: kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal)
            ?? 0
        let safetyFrames = readUInt32Property(deviceID, selector: kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let latencyFrames = readUInt32Property(deviceID, selector: kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let bufMs = sampleRate > 0 ? (Double(bufferFrames) / sampleRate) * 1000.0 : 0.0

        PerfLogger.shared.log(String(
            format: "[AUDIO DEVICE] '%@' sr=%.0f Hz buf=%u frames (%.2f ms) safety=%u latency=%u",
            name, sampleRate, bufferFrames, bufMs, safetyFrames, latencyFrames
        ))
    }
}

// MARK: - Lock-Free Audio Tap Glitch Tracker (Channel EQ & Master Output)

final class AudioTapGlitchTracker {
    private let label: String
    private let clipCount = AtomicInt32Box()
    private let nonFiniteCount = AtomicInt32Box()
    private let maxPeakMilli = AtomicInt32Box()
    private let sampleGapCount = AtomicInt32Box()
    private let maxSampleGapFrames = AtomicInt32Box()
    private let timingJitterCount = AtomicInt32Box()
    private let maxTimingGapMsTenths = AtomicInt32Box()

    // Accesso esclusivo al thread tap (reset protetto da generation token).
    private let timingGeneration = AtomicInt32Box(1)
    private var tapSeenGeneration: Int32 = 0
    private var lastSampleTime: AVAudioFramePosition = 0
    private var hasLastSampleTime: Bool = false
    private var lastHostTicks: UInt64 = 0

    private var lastReportTicks: UInt64 = 0

    init(label: String) {
        self.label = label
    }

    func resetTiming() {
        let next = timingGeneration.load() &+ 1
        timingGeneration.store(next == 0 ? 1 : next)
        _ = clipCount.exchangeZero()
        _ = nonFiniteCount.exchangeZero()
        _ = maxPeakMilli.exchangeZero()
        _ = sampleGapCount.exchangeZero()
        _ = maxSampleGapFrames.exchangeZero()
        _ = timingJitterCount.exchangeZero()
        _ = maxTimingGapMsTenths.exchangeZero()
    }

    func recordTapObservation(
        peakLinear: Float,
        frameCount: Int,
        sampleRate: Double,
        when: AVAudioTime
    ) {
        guard Diagnostics.isEnabled else { return }
        let gen = timingGeneration.load()
        if gen != tapSeenGeneration {
            tapSeenGeneration = gen
            hasLastSampleTime = false
            lastSampleTime = 0
            lastHostTicks = 0
        }

        if !peakLinear.isFinite {
            nonFiniteCount.increment()
        } else {
            let clampedMilli = Int32(min(100_000.0, Double(peakLinear) * 1000.0))
            maxPeakMilli.updateMax(clampedMilli)
            if peakLinear > 1.001 {
                clipCount.increment()
            }
        }

        if when.isSampleTimeValid {
            let st = when.sampleTime
            if hasLastSampleTime {
                let delta = st - lastSampleTime
                if delta > 1 || delta < -1 {
                    sampleGapCount.increment()
                    let absDelta = delta == Int64.min ? Int64.max : abs(delta)
                    let absGap = Int32(min(Int64(Int32.max - 1), absDelta))
                    maxSampleGapFrames.updateMax(absGap)
                }
            }
            lastSampleTime = st + AVAudioFramePosition(frameCount)
            hasLastSampleTime = true
        }

        let nowTicks = HostTimeClock.nowTicks()
        if lastHostTicks != 0 && sampleRate > 0 && frameCount > 0 {
            let actualMs = HostTimeClock.milliseconds(from: lastHostTicks, to: nowTicks)
            let expectedMs = (Double(frameCount) / sampleRate) * 1000.0
            let thresholdMs = max(expectedMs * 2.2, expectedMs + 25.0)
            if actualMs > thresholdMs {
                timingJitterCount.increment()
                let tenths = Int32(min(Double(Int32.max - 1), actualMs * 10.0))
                maxTimingGapMsTenths.updateMax(tenths)
            }
        }
        lastHostTicks = nowTicks
    }

    func flushAndLogIfNeeded(nowTicks: UInt64 = HostTimeClock.nowTicks()) {
        guard Diagnostics.isEnabled else { return }
        let sinceLastMs = lastReportTicks == 0 ? 1000.0 : HostTimeClock.milliseconds(from: lastReportTicks, to: nowTicks)
        guard sinceLastMs >= 450.0 else { return }

        let clips = clipCount.exchangeZero()
        let nans = nonFiniteCount.exchangeZero()
        let peakMilli = maxPeakMilli.exchangeZero()
        let gaps = sampleGapCount.exchangeZero()
        let maxGapFrames = maxSampleGapFrames.exchangeZero()
        let jitters = timingJitterCount.exchangeZero()
        let maxGapMs = Double(maxTimingGapMsTenths.exchangeZero()) / 10.0

        guard clips > 0 || nans > 0 || gaps > 0 || jitters > 0 else {
            return
        }

        lastReportTicks = nowTicks

        var parts: [String] = []
        if nans > 0 {
            parts.append("NaN/Inf=\(nans)")
        }
        if clips > 0 {
            let peakLin = Float(peakMilli) / 1000.0
            let peakDB = peakLin > 0 ? 20.0 * log10f(peakLin) : 0.0
            parts.append(String(format: "clip(>0dBFS)=%dx (max %+.1f dBFS)", clips, peakDB))
        }
        if gaps > 0 {
            parts.append("sampleGap=\(gaps)x (max \(maxGapFrames) frames)")
        }
        if jitters > 0 {
            parts.append(String(format: "tapJitter=%dx (maxGap=%.1f ms)", jitters, maxGapMs))
        }

        PerfLogger.shared.log("[GLITCH \(label)] \(parts.joined(separator: " | ")) (contesto: \(PerfLogger.shared.currentContext))")
    }
}
