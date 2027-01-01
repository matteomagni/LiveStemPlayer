import Foundation
import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudioKit
import AppKit
import Combine
import CoreMIDI
import Darwin

// MARK: - AU Plugin GUI Window Manager

private enum AuxPluginSlot: Hashable {
    case channelPreInsert(Int)
    case channelInsert(Int)
    case aux1
    case aux2
    case master
}

private final class PluginWindowCloseProxy: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    private var frameObserver: NSObjectProtocol?

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    deinit {
        invalidateObservers()
    }

    func attachFrameObserver(_ observer: NSObjectProtocol) {
        invalidateObservers()
        frameObserver = observer
    }

    func invalidateObservers() {
        if let observer = frameObserver {
            NotificationCenter.default.removeObserver(observer)
            frameObserver = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        invalidateObservers()
        onClose()
    }
}

private final class PluginGUIWindowManager {
    private struct WindowEntry {
        let window: NSWindow
        let delegateProxy: PluginWindowCloseProxy
        let audioUnitID: ObjectIdentifier
    }

    private var entries: [AuxPluginSlot: WindowEntry] = [:]
    private var requestTokens: [AuxPluginSlot: UUID] = [:]

    func openGUI(
        for audioUnit: AVAudioUnit,
        slot: AuxPluginSlot,
        title: String,
        forceGeneric: Bool = false,
        isStillActive: @escaping () -> Bool
    ) {
        let totalStart = HostTimeClock.nowTicks()
        PerfLogger.shared.pushContext("openGUI: \(title)")
        defer { PerfLogger.shared.popContext() }

        if !forceGeneric,
           let existing = entries[slot],
           existing.audioUnitID == ObjectIdentifier(audioUnit) {
            existing.window.title = title
            existing.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            let elapsedMs = HostTimeClock.milliseconds(from: totalStart)
            if elapsedMs >= 80.0 {
                PerfLogger.shared.log(String(
                    format: "[PERF GUI] reuse '%@' -> %.1f ms",
                    title,
                    elapsedMs
                ))
            }
            return
        }

        let closeStart = HostTimeClock.nowTicks()
        closeWindow(for: slot)
        let closeMs = HostTimeClock.milliseconds(from: closeStart)

        if forceGeneric {
            let genStart = HostTimeClock.nowTicks()
            let genericVC = makeGenericAUViewController(for: audioUnit.audioUnit)
            let genMs = HostTimeClock.milliseconds(from: genStart)
            let presentStart = HostTimeClock.nowTicks()
            presentViewController(
                genericVC,
                audioUnit: audioUnit,
                slot: slot,
                title: "\(title) (Params)"
            )
            let presentMs = HostTimeClock.milliseconds(from: presentStart)
            let totalMs = HostTimeClock.milliseconds(from: totalStart)
            PerfLogger.shared.log(String(
                format: "[PERF GUI] generic '%@' close=%.1fms makeGeneric=%.1fms present=%.1fms TOTAL=%.1fms",
                title, closeMs, genMs, presentMs, totalMs
            ))
            return
        }

        // Per AUv2 (es. Waves), carica prima direttamente CocoaUI in-process
        // evitando il wrapper requestViewController che su Catalina puo' impallare OpenGL.
        let cocoaStart = HostTimeClock.nowTicks()
        if let cocoaView = loadAUv2CocoaView(for: audioUnit.audioUnit, title: title) {
            let cocoaMs = HostTimeClock.milliseconds(from: cocoaStart)
            let presentStart = HostTimeClock.nowTicks()
            presentDirectCocoaView(
                cocoaView,
                audioUnit: audioUnit,
                slot: slot,
                title: title
            )
            let presentMs = HostTimeClock.milliseconds(from: presentStart)
            let totalMs = HostTimeClock.milliseconds(from: totalStart)
            if totalMs >= 80.0 {
                PerfLogger.shared.log(String(
                    format: "[PERF GUI] directCocoa '%@' close=%.1fms loadCocoaUI=%.1fms present=%.1fms TOTAL=%.1fms",
                    title, closeMs, cocoaMs, presentMs, totalMs
                ))
            }
            return
        }
        let cocoaProbeMs = HostTimeClock.milliseconds(from: cocoaStart)

        let token = UUID()
        requestTokens[slot] = token
        let requestSentTicks = HostTimeClock.nowTicks()
        PerfLogger.shared.log(String(
            format: "[PERF GUI] requestViewController avviato '%@' (cocoaProbe=%.1fms)",
            title, cocoaProbeMs
        ))

        audioUnit.auAudioUnit.requestViewController { [weak self] viewController in
            DispatchQueue.main.async {
                guard let self = self,
                      self.requestTokens[slot] == token,
                      isStillActive() else {
                    return
                }

                let waitMs = HostTimeClock.milliseconds(from: requestSentTicks)
                PerfLogger.shared.pushContext("openGUI(async): \(title)")
                defer { PerfLogger.shared.popContext() }

                let resolveStart = HostTimeClock.nowTicks()
                let resolvedController: NSViewController
                let kindLabel: String
                if let customVC = viewController {
                    resolvedController = customVC
                    kindLabel = "AUv3/VC"
                } else {
                    resolvedController = self.makeGenericAUViewController(for: audioUnit.audioUnit)
                    kindLabel = "genericFallback"
                }
                let resolveMs = HostTimeClock.milliseconds(from: resolveStart)

                let presentStart = HostTimeClock.nowTicks()
                self.presentViewController(
                    resolvedController,
                    audioUnit: audioUnit,
                    slot: slot,
                    title: title
                )
                let presentMs = HostTimeClock.milliseconds(from: presentStart)
                PerfLogger.shared.log(String(
                    format: "[PERF GUI] %@ '%@' asyncWait=%.1fms resolve=%.1fms present=%.1fms",
                    kindLabel, title, waitMs, resolveMs, presentMs
                ))
            }
        }
    }

    func closeWindow(for slot: AuxPluginSlot) {
        requestTokens[slot] = UUID()

        guard let entry = entries.removeValue(forKey: slot) else {
            return
        }

        entry.delegateProxy.invalidateObservers()
        entry.window.delegate = nil
        entry.window.orderOut(nil)
        entry.window.contentViewController = nil
        entry.window.contentView = nil
        entry.window.close()
    }

    func closeAll() {
        for slot in Array(entries.keys) {
            closeWindow(for: slot)
        }
        requestTokens.removeAll()
    }

    private func clampPopupSize(_ size: NSSize) -> NSSize {
        let fallback = NSSize(
            width: size.width > 50 ? size.width : 800,
            height: size.height > 50 ? size.height : 560
        )
        guard let visible = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame else {
            return fallback
        }
        return NSSize(
            width: min(fallback.width, max(360, visible.width - 40)),
            height: min(fallback.height, max(260, visible.height - 60))
        )
    }

    private func resolvedCocoaViewSize(for view: NSView) -> NSSize {
        var width = view.frame.size.width
        var height = view.frame.size.height

        let boundsSize = view.bounds.size
        if boundsSize.width > 50 && boundsSize.width <= 2400 {
            width = max(width, boundsSize.width)
        }
        if boundsSize.height > 50 && boundsSize.height <= 2400 {
            height = max(height, boundsSize.height)
        }

        for subview in view.subviews where !subview.isHidden {
            let subMaxX = subview.frame.maxX
            let subMaxY = subview.frame.maxY
            if subMaxX > 50 && subMaxX <= 2400 {
                width = max(width, subMaxX)
            }
            if subMaxY > 50 && subMaxY <= 2400 {
                height = max(height, subMaxY)
            }
        }

        return clampPopupSize(NSSize(width: width, height: height))
    }

    private func presentDirectCocoaView(
        _ cocoaView: NSView,
        audioUnit: AVAudioUnit,
        slot: AuxPluginSlot,
        title: String
    ) {
        closeWindow(for: slot)

        let targetSize = resolvedCocoaViewSize(for: cocoaView)
        cocoaView.frame = NSRect(origin: .zero, size: targetSize)
        cocoaView.bounds = NSRect(origin: .zero, size: targetSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: targetSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentMinSize = NSSize(width: 320, height: 220)

        let proxy = PluginWindowCloseProxy { [weak self, weak window] in
            guard let self = self, let window = window else { return }
            if let current = self.entries[slot], current.window === window {
                current.window.contentView = nil
                self.entries.removeValue(forKey: slot)
            }
        }

        window.delegate = proxy
        window.contentView = cocoaView
        window.setContentSize(targetSize)
        window.center()

        cocoaView.postsFrameChangedNotifications = true
        var isSyncingWindowSize = false
        let frameObs = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: cocoaView,
            queue: .main
        ) { [weak self, weak window, weak cocoaView] _ in
            guard let self = self,
                  let window = window,
                  let cocoaView = cocoaView,
                  !isSyncingWindowSize,
                  !window.inLiveResize else {
                return
            }
            let viewSize = self.clampPopupSize(cocoaView.frame.size)
            let currentContent = window.contentLayoutRect.size
            if abs(viewSize.width - currentContent.width) > 1.5 ||
                abs(viewSize.height - currentContent.height) > 1.5 {
                isSyncingWindowSize = true
                window.setContentSize(viewSize)
                if cocoaView.bounds.size != viewSize {
                    cocoaView.bounds = NSRect(origin: .zero, size: viewSize)
                }
                isSyncingWindowSize = false
            }
        }
        proxy.attachFrameObserver(frameObs)

        entries[slot] = WindowEntry(
            window: window,
            delegateProxy: proxy,
            audioUnitID: ObjectIdentifier(audioUnit)
        )

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func presentViewController(
        _ viewController: NSViewController,
        audioUnit: AVAudioUnit,
        slot: AuxPluginSlot,
        title: String
    ) {
        closeWindow(for: slot)

        let pref = viewController.preferredContentSize
        let viewSize = viewController.view.frame.size
        let width = pref.width > 50 ? pref.width : (viewSize.width > 50 ? viewSize.width : 800)
        let height = pref.height > 50 ? pref.height : (viewSize.height > 50 ? viewSize.height : 560)
        let targetSize = clampPopupSize(NSSize(width: width, height: height))

        if viewController.preferredContentSize.width <= 0 ||
           viewController.preferredContentSize.height <= 0 {
            viewController.preferredContentSize = targetSize
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: targetSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentMinSize = NSSize(width: 320, height: 220)

        let proxy = PluginWindowCloseProxy { [weak self, weak window] in
            guard let self = self, let window = window else { return }
            if let current = self.entries[slot], current.window === window {
                current.window.contentViewController = nil
                self.entries.removeValue(forKey: slot)
            }
        }

        window.delegate = proxy
        window.contentViewController = viewController
        window.setContentSize(targetSize)
        window.center()

        entries[slot] = WindowEntry(
            window: window,
            delegateProxy: proxy,
            audioUnitID: ObjectIdentifier(audioUnit)
        )

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeGenericAUViewController(
        for audioUnit: AudioUnit
    ) -> NSViewController {
        let genericView = AUGenericView(audioUnit: audioUnit)
        genericView.showsExpertParameters = false

        let docWidth = max(460, genericView.frame.width)
        let docHeight = max(240, genericView.frame.height)
        genericView.frame = NSRect(x: 0, y: 0, width: docWidth, height: docHeight)

        let windowSize = NSSize(
            width: min(760, docWidth + 24),
            height: min(620, docHeight + 16)
        )

        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: windowSize))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.documentView = genericView

        let controller = NSViewController()
        controller.view = scrollView
        controller.preferredContentSize = windowSize
        return controller
    }

    private func loadAUv2CocoaView(for audioUnit: AudioUnit, title: String) -> NSView? {
        var dataSize: UInt32 = 0
        var writable: DarwinBoolean = false

        let infoStatus = AudioUnitGetPropertyInfo(
            audioUnit,
            kAudioUnitProperty_CocoaUI,
            kAudioUnitScope_Global,
            0,
            &dataSize,
            &writable
        )

        guard infoStatus == noErr,
              dataSize >= UInt32(MemoryLayout<AudioUnitCocoaViewInfo>.size) else {
            return nil
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioUnitCocoaViewInfo>.alignment
        )
        defer { rawPtr.deallocate() }

        let getStatus = AudioUnitGetProperty(
            audioUnit,
            kAudioUnitProperty_CocoaUI,
            kAudioUnitScope_Global,
            0,
            rawPtr,
            &dataSize
        )

        guard getStatus == noErr else {
            return nil
        }

        let viewInfo = rawPtr.bindMemory(
            to: AudioUnitCocoaViewInfo.self,
            capacity: 1
        ).pointee

        let bundleURL = viewInfo.mCocoaAUViewBundleLocation.takeUnretainedValue() as URL
        let className = viewInfo.mCocoaAUViewClass.takeUnretainedValue() as String

        guard let bundle = Bundle(url: bundleURL) else {
            return nil
        }

        let bundleStart = HostTimeClock.nowTicks()
        if !bundle.isLoaded && !bundle.load() {
            return nil
        }
        let bundleLoadMs = HostTimeClock.milliseconds(from: bundleStart)

        guard let factoryClass = bundle.classNamed(className) as? NSObject.Type else {
            return nil
        }

        let factory = factoryClass.init()
        let selector = NSSelectorFromString("uiViewForAudioUnit:withSize:")
        guard factory.responds(to: selector) else {
            return nil
        }

        typealias CreateViewIMP = @convention(c) (
            AnyObject,
            Selector,
            AudioUnit,
            NSSize
        ) -> Unmanaged<NSView>?

        let imp = factory.method(for: selector)
        let createView = unsafeBitCast(imp, to: CreateViewIMP.self)

        let createStart = HostTimeClock.nowTicks()
        let view = createView(
            factory,
            selector,
            audioUnit,
            NSSize(width: 800, height: 560)
        )?.takeUnretainedValue()
        let createViewMs = HostTimeClock.milliseconds(from: createStart)

        if bundleLoadMs >= 80.0 || createViewMs >= 80.0 {
            PerfLogger.shared.log(String(
                format: "[PERF GUI] CocoaUI '%@' class=%@ bundleLoad=%.1fms uiView=%.1fms",
                title, className, bundleLoadMs, createViewMs
            ))
        }

        return view
    }
}

// MARK: - AUX Effect Type

enum AuxEffectType: String, CaseIterable, Identifiable {
    case reverb = "Reverb"
    case delay = "Delay"
    case distortion = "Distortion"

    var id: String { rawValue }

    var defaultDisplayName: String {
        switch self {
        case .reverb:
            return "Default Reverb"
        case .delay:
            return "Default Delay"
        case .distortion:
            return "Default Distortion"
        }
    }
}

class LiveStemBackend: ObservableObject {

    let engine = AVAudioEngine()

    private let stereoFormat = AVAudioFormat(
        standardFormatWithSampleRate: 44100.0,
        channels: 2
    )!

    // Gli 8 canali del mixer stem
    @Published var channels: [AudioChannelStrip] = [] {
        didSet {
            midiFaderStripsLock.lock()
            midiFaderStrips = channels
            midiFaderStripsLock.unlock()
        }
    }
    /// Copia dei canali leggibile dal thread CoreMIDI, per applicare il
    /// volume dei fader senza passare dal main thread.
    private let midiFaderStripsLock = NSLock()
    private var midiFaderStrips: [AudioChannelStrip] = []
    private static let meterTapPointDefaultsKey = "LiveStemPlayer.meterTapPoint"
    private static let launchControlLEDTemplateDefaultsKey = "LiveStemPlayer.launchControlLEDTemplate"
    /// Template del Launch Control XL a cui l'app manda i colori dei LED
    /// (0-7 = User 1-8, 8-15 = Factory 1-8, -1 = LED spenti). Lo sceglie
    /// l'utente nella GUI e resta salvato; nessun template e' scritto nel codice.
    @Published var launchControlLEDTemplate: Int = {
        let stored = UserDefaults.standard.object(forKey: "LiveStemPlayer.launchControlLEDTemplate") as? Int
        if let value = stored, (0..<16).contains(value) { return value }
        return -1
    }() {
        didSet {
            guard launchControlLEDTemplate != oldValue else { return }
            UserDefaults.standard.set(launchControlLEDTemplate, forKey: Self.launchControlLEDTemplateDefaultsKey)
            syncAllChannelLEDs()
        }
    }
    private static let faderCurveDefaultsKey = "LiveStemPlayer.faderCurve"
    /// Curva dei fader di canale (app e Launch Control), ricordata tra un avvio e l'altro.
    @Published var faderCurve: FaderCurve = FaderCurve(
        rawValue: UserDefaults.standard.string(forKey: "LiveStemPlayer.faderCurve") ?? ""
    ) ?? .gradual {
        didSet {
            guard faderCurve != oldValue else { return }
            UserDefaults.standard.set(faderCurve.rawValue, forKey: Self.faderCurveDefaultsKey)
            channels.forEach { $0.setFaderCurve(faderCurve) }
        }
    }
    /// Punto di misura dei meter di canale (PRE / POST), ricordato tra un avvio e l'altro.
    @Published var meterTapPoint: MeterTapPoint = MeterTapPoint(
        rawValue: UserDefaults.standard.string(forKey: "LiveStemPlayer.meterTapPoint") ?? ""
    ) ?? .post {
        didSet {
            guard meterTapPoint != oldValue else { return }
            UserDefaults.standard.set(meterTapPoint.rawValue, forKey: Self.meterTapPointDefaultsKey)
            applyEffectiveMeterTapPoint()
        }
    }

    /// In Live-Set i meter di canale sono bloccati su PRE; in Prepare vale
    /// la scelta PRE/POST dell'utente (che resta salvata).
    var effectiveMeterTapPoint: MeterTapPoint {
        operatingMode == .liveSet ? .pre : meterTapPoint
    }

    /// Prepare: PAD OFF = bypass vero (meno CPU). Live-Set: mai bypass, solo crossfade.
    private func applyInsertBypassPolicy() {
        let hardBypass = operatingMode != .liveSet
        for channel in channels {
            channel.usesHardInsertBypass = hardBypass
        }
    }

    private func applyEffectiveMeterTapPoint() {
        let point = effectiveMeterTapPoint
        for channel in channels {
            channel.setMeterTapPoint(point)
        }
    }

    // Playlist Stem Pack
    private static let customStemPacksDirectoryDefaultsKey = "LiveStemPlayer.customStemPacksDirectoryPath"
    /// Tutti gli stempack della cartella, anche quelli fuori dalla scaletta attiva.
    @Published var availablePacks: [StemPackItem] = [] {
        didSet { refreshSetlistPacks() }
    }
    /// Scalette della cartella StemPacks; nil se la cartella non e' disponibile.
    @Published private(set) var setlistLibrary: SetlistLibrary? = nil {
        didSet { refreshSetlistPacks() }
    }
    /// Brani della scaletta attiva, in ordine.
    @Published private(set) var setlistPacks: [StemPackItem] = []
    /// Posizione selezionata in `setlistPacks`.
    @Published var highlightedPackIndex: Int = 0
    @Published var loadedPackName: String = "Nessun pack"
    @Published var loadedPackURL: URL? = nil
    @Published var isPlaying: Bool = false
    @Published var isLoadingPack: Bool = false
    @Published private(set) var activePackBPM: Double = 120.0
    @Published private(set) var activePackTrimSeconds: Double = 0.0
    @Published private(set) var hasAnyLoadedStem: Bool = false
    @Published private(set) var packSaveMessage: String? = nil
    @Published private(set) var packSaveIsError: Bool = false
    @Published private(set) var isImportingPack: Bool = false
    @Published private(set) var stemPacksDirectoryPath: String = ""
    @Published private(set) var isUsingCustomStemPacksDirectory: Bool = false
    @Published private(set) var stemPacksDirectoryError: String? = nil
    @Published private(set) var insertCleanupStatusMessage: String? = nil
    @Published private(set) var insertCleanupIsError: Bool = false
    @Published private(set) var operatingMode: MixerOperatingMode = .prepare {
        didSet {
            guard operatingMode != oldValue else { return }
            applyEffectiveMeterTapPoint()
            applyInsertBypassPolicy()
            stemSeparator.setPaused(operatingMode == .liveSet)
        }
    }
    @Published private(set) var isFreezingPack: Bool = false
    @Published private(set) var freezeStatusMessage: String? = nil
    @Published private(set) var hasUnfrozenPrepareChanges: Bool = false
    private var isApplyingPackConfigurationState: Bool = false
    private var originalStemURLsByChannel: [URL?] = [URL?](repeating: nil, count: 6)
    private var lastFrozenPreInsertStates: [Data?] = [Data?](repeating: nil, count: 6)
    private let packFreezeQueue = DispatchQueue(
        label: "com.livestemplayer.packfreeze",
        qos: .userInitiated
    )
    private var bpmTapTimestamps: [UInt64] = []
    private var bpmPersistWorkItem: DispatchWorkItem?

    // MARK: - MASTER FX (Post-MainMixer Output)

    private var masterFXNode: AVAudioUnit?
    private var masterFXInputFormat: AVAudioFormat?
    private var masterFXOutputFormat: AVAudioFormat?
    @Published private(set) var masterPluginName: String?
    @Published private(set) var masterPluginError: String?

    private var masterPluginLoadRequestID = UUID()

    private let masterPluginInputAdapter = AVAudioMixerNode()
    private let masterPluginOutputAdapter = AVAudioMixerNode()
    private let masterPostFXMixer = AVAudioMixerNode()

    // MARK: - AUX Effect Selection

    @Published private(set) var aux1EffectType: AuxEffectType = .reverb
    @Published private(set) var aux2EffectType: AuxEffectType = .delay

    private var aux1FXNode: AVAudioUnitEffect = AVAudioUnitReverb()
    let aux1FXMixer = AVAudioMixerNode()

    // Plugin Audio Unit selezionato per AUX1
    private var aux1CustomFXNode: AVAudioUnit?
    private var aux1CustomInputFormat: AVAudioFormat?
    private var aux1CustomOutputFormat: AVAudioFormat?
    @Published private(set) var aux1PluginName: String?
    @Published private(set) var aux1PluginError: String?

    private var aux1PluginLoadRequestID = UUID()

    // Adattatori formato AUX1
    private let aux1PluginInputAdapter = AVAudioMixerNode()
    private let aux1PluginOutputAdapter = AVAudioMixerNode()

    private var aux2FXNode: AVAudioUnitEffect = AVAudioUnitDelay()
    let aux2FXMixer = AVAudioMixerNode()

    // Plugin Audio Unit selezionato per AUX2
    private var aux2CustomFXNode: AVAudioUnit?
    private var aux2CustomInputFormat: AVAudioFormat?
    private var aux2CustomOutputFormat: AVAudioFormat?
    @Published private(set) var aux2PluginName: String?
    @Published private(set) var aux2PluginError: String?

    private var aux2PluginLoadRequestID = UUID()

    // Adattatori formato AUX2
    private let aux2PluginInputAdapter = AVAudioMixerNode()
    private let aux2PluginOutputAdapter = AVAudioMixerNode()

    // MARK: - AUX 1 Parameters

    @Published var aux1ReverbWetDry: Float = 100 {
        didSet { applyAux1Parameters() }
    }

    @Published var aux1DelayTime: Double = 0.254 {
        didSet { applyAux1Parameters() }
    }

    @Published var aux1DelayFeedback: Float = 60 {
        didSet { applyAux1Parameters() }
    }

    @Published var aux1DelayLowPass: Float = 15000 {
        didSet { applyAux1Parameters() }
    }

    @Published var aux1DelayWetDry: Float = 100 {
        didSet { applyAux1Parameters() }
    }

    @Published var aux1DistortionPreGain: Float = 0 {
        didSet { applyAux1Parameters() }
    }

    @Published var aux1DistortionWetDry: Float = 100 {
        didSet { applyAux1Parameters() }
    }

    // MARK: - AUX 2 Parameters

    @Published var aux2ReverbWetDry: Float = 100 {
        didSet { applyAux2Parameters() }
    }

    @Published var aux2DelayTime: Double = 0.254 {
        didSet { applyAux2Parameters() }
    }

    @Published var aux2DelayFeedback: Float = 60 {
        didSet { applyAux2Parameters() }
    }

    @Published var aux2DelayLowPass: Float = 15000 {
        didSet { applyAux2Parameters() }
    }

    @Published var aux2DelayWetDry: Float = 100 {
        didSet { applyAux2Parameters() }
    }

    @Published var aux2DistortionPreGain: Float = 0 {
        didSet { applyAux2Parameters() }
    }

    @Published var aux2DistortionWetDry: Float = 100 {
        didSet { applyAux2Parameters() }
    }

    /// Registrazione dell'uscita master (tasto REC / Record Arm).
    let sessionRecorder = SessionRecorder()

    private(set) lazy var stemSeparator: StemSeparator = {
        let separator = StemSeparator()
        separator.packsRootProvider = { [weak self] in self?.resolveStemPacksDirectory() }
        separator.onPackReady = { [weak self] url in self?.scanStemPacksWhenIdle(adding: url) }
        separator.setPaused(self.operatingMode == .liveSet)
        return separator
    }()

    private var meterTimer: Timer?
    private var uiTimerTickCounter: Int = 0
    private let masterLeftMeterAccumulator = MeterPeakAccumulator()
    private let masterRightMeterAccumulator = MeterPeakAccumulator()
    private var isMasterMeterTapInstalled: Bool = false
    /// Nodo su cui è installato il tap dei meter master: l'uscita diretta del
    /// Master FX (es. L1) se presente, altrimenti l'uscita del mixer principale.
    private var masterMeterTapNode: AVAudioNode?

    private let mainThreadWatchdog = MainThreadWatchdog()
    private let coreAudioMonitor = CoreAudioGlitchMonitor()
    private let masterTapGlitchTracker = AudioTapGlitchTracker(label: "MASTER OUT")
    private var lastMeterTimerTicks: UInt64 = 0
    /// Tick di meter da saltare dopo un aggiornamento lento: i meter possono
    /// rallentare, l'audio no (il main thread resta libero per il resto).
    private var meterSkipTicks: Int = 0
    private var aux2ObserverWindowStartTicks: UInt64 = 0
    private var aux2ObserverBurstCount: Int = 0

    let masterLeftMeter: ChannelMeterModel
    let masterRightMeter: ChannelMeterModel

    private var aux2TimeParameter: AUParameter?
    private var aux2FeedbackParameter: AUParameter?
    private var aux2TimeBounds: (min: Float, max: Float) = (0.0, 1.0)
    private var aux2TimeCurve: [(auValue: Float, ms: Float)] = []
    private var aux2ObservedParameterTree: AUParameterTree?
    private var aux2ParameterObserverToken: AUParameterObserverToken?
    private var isSyncingAux2PluginKnobs: Bool = false
    private var isApplyingLoadedAuxParameters: Bool = false
    private var lastControllerAux2TimeWriteTicks: UInt64 = 0
    private var lastControllerAux2FeedbackWriteTicks: UInt64 = 0

    private var latencyCriticalActivity: NSObjectProtocol?
    private var isEngineRunning: Bool = false
    private var isReconfiguringAudioGraph: Bool = false
    /// Falso fino al primo pack applicato: quello carica i suoi AUX. Dal secondo
    /// in poi AUX1/AUX2 e i ritorni CH7/CH8 restano quelli in uso, così le code
    /// di delay e riverbero non si interrompono.
    private var hasAppliedFirstPack: Bool = false
    private var packLoadGeneration = UUID()
    private let packLoadGenerationLock = NSLock()
    private let packDecodeQueue = DispatchQueue(
        label: "com.livestemplayer.packdecode",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let packDecodeSemaphore = DispatchSemaphore(value: 2)
    private var configChangeObserver: NSObjectProtocol?

    private func setCurrentPackLoadGeneration(_ id: UUID) {
        packLoadGenerationLock.lock()
        packLoadGeneration = id
        packLoadGenerationLock.unlock()
    }

    private func isCurrentPackLoadGeneration(_ id: UUID) -> Bool {
        packLoadGenerationLock.lock()
        let current = packLoadGeneration
        packLoadGenerationLock.unlock()
        return current == id
    }

    // CoreMIDI
    private var midiClient = MIDIClientRef()
    private var midiInputPort = MIDIPortRef()
    private var connectedMIDISources = Set<MIDIEndpointRef>()
    private var pressedEffectNotes: Set<UInt8> = []
    private let midiPendingLock = NSLock()
    private var pendingContinuousCCValues: [UInt16: UInt8] = [:]
    private var pendingContinuousCCOrder: [UInt16] = []
    private var pendingDiscreteMIDI: [(type: UInt8, number: UInt8, value: UInt8, arrivalTicks: UInt64)] = []
    private var pendingMIDIFirstArrivalTicks: UInt64 = 0
    private var pendingMIDIIncomingCount: Int = 0
    private var isMIDIDrainScheduled: Bool = false

    private var midiOutputPort = MIDIPortRef()
    private var midiDestination = MIDIEndpointRef()
    private let midiOutputQueue = DispatchQueue(
        label: "com.livestemplayer.midiout",
        qos: .userInteractive
    )

    private var channelStateSubscriptions = Set<AnyCancellable>()
    private let pluginWindowManager = PluginGUIWindowManager()

    private static let defaultPadConfig = FXSlotConfiguration(
        builtInEffectRawValue: AuxEffectType.reverb.rawValue,
        pluginName: "MetaFlanger (m->s)",
        componentDescription: AudioComponentDescriptorData(
            componentType: 1635083896,
            componentSubType: 1179405912,
            componentManufacturer: 1802721110
        ),
        fullStateData: Data(
            base64Encoded: "YnBsaXN0MDDYAQIDBAUGBwgJCgsTFBUWF1R0eXBlVG5hbWVcZWxlbWVudC1uYW1lV3N1YnR5cGVaV2F2ZXNfWFBzdFRkYXRhV3ZlcnNpb25cbWFudWZhY3R1cmVyEmF1ZnheTXV0cm9uIEJpcGhhc2XSDA0OEVExUTLRDxBRMF5NYWluIElucHV0IEJ1c9EPEl8QD01haW4gT3V0cHV0IEJ1cxJGTE5YTxEDqgAAA6oAAAAEAAAAAUZMTlhzZXRBAAADilhQc3Q8UHJlc2V0Q2h1bmtYTUxUcmVlIHZlcnNpb249IjIiPgogICAgPFByZXNldCBOYW1lPSJNdXRyb24gQmlwaGFzZSIgR2VuZXJpY1R5cGU9IkZMTkciPgogICAgICAgIDxQcmVzZXRIZWFkZXI+CiAgICAgICAgICAgIDxQbHVnaW5OYW1lPk1ldGFGbGFuZ2VyPC9QbHVnaW5OYW1lPgogICAgICAgICAgICA8UGx1Z2luU3ViQ29tcD5GTE5YPC9QbHVnaW5TdWJDb21wPgogICAgICAgICAgICA8UGx1Z2luVmVyc2lvbj4xMi4wLjA8L1BsdWdpblZlcnNpb24+CiAgICAgICAgICAgIDxBY3RpdmVTZXR1cD5TRVRVUF9BPC9BY3RpdmVTZXR1cD4KICAgICAgICAgICAgPFJlYWRPbmx5PnRydWU8L1JlYWRPbmx5PgogICAgICAgIDwvUHJlc2V0SGVhZGVyPgogICAgICAgIDxQcmVzZXREYXRhIFNldHVwPSJTRVRVUF9BIiBTZXR1cE5hbWU9Ik11dHJvbiBCaXBoYXNlIj4KICAgICAgICAgICAgPFBhcmFtZXRlcnMgVHlwZT0iUmVhbFdvcmxkIj4wLjExOTk5OTk5OTk5OTk5OTk5NTU2IDAuMTAwMDAwMDAwMDAwMDAwMDA1NTUgMCAxIDkgMC44MDAwMDAwMDAwMDAwMDAwNDQ0MSAxIDAuNDAwMDAwMDAwMDAwMDAwMDIyMiAxIDEuMTk5OTk5OTk5OTk5OTk5OTU1NgoxIDAgKiAqIDE4MCAwICogKiAqCjEgMSAwIDAgMSAqIDwvUGFyYW1ldGVycz4KICAgICAgICA8L1ByZXNldERhdGE+CiAgICAgICAgPFByZXNldERhdGEgU2V0dXA9IlNFVFVQX0IiPgogICAgICAgICAgICA8UGFyYW1ldGVycyBUeXBlPSJSZWFsV29ybGQiPjEgMC4yMDAwMDAwMDAwMDAwMDAwMTExIDAgMCAyLjIwMDAwMDAwMDAwMDAwMDE3NzYgMC41IDAgMC41IDAgMQoxIDAgKiAqIDAgMCAqICogKgowIDAgMCAwIDEgKiA8L1BhcmFtZXRlcnM+CiAgICAgICAgPC9QcmVzZXREYXRhPgogICAgPC9QcmVzZXQ+CjwvUHJlc2V0Q2h1bmtYTUxUcmVlPgpdAAIATxCUAAAAAAAAAAAAAAARAAAAAEQ1AAAAAAABQvAAAAAAAAJDtIAAAAAAA0PIAAAAAAAEQ/oAAAAAAAVESAAAAAAABj+AAAAAAAAHP4AAAAAAAAgAAAAAAAAACT+AAAAAAAAKQ+qAAAAAAAs/gAAAAAAADER6AAAAAAANP4AAAAAAAA4/gAAAAAAADwAAAAAAAAAQAAAAABAAEmtzV1YACAAZAB4AIwAwADgAQwBIAFAAXQBiAHEAdgB4AHoAfQB/AI4AkQCjAKgEVgTtBO8AAAAAAAACAQAAAAAAAAAYAAAAAAAAAAAAAAAAAAAE9A==",
            options: .ignoreUnknownCharacters
        )
    )

    private static let defaultAux1Config = FXSlotConfiguration(
        builtInEffectRawValue: AuxEffectType.reverb.rawValue,
        pluginName: "Convology XT",
        componentDescription: AudioComponentDescriptorData(
            componentType: 1635083896,
            componentSubType: 1129732180,
            componentManufacturer: 1231901285
        ),
        fullStateData: Data(
            base64Encoded: "YnBsaXN0MDDYAQIDBAUGBwgJCgsTFBUWF1dzdWJ0eXBlVG5hbWVcZWxlbWVudC1uYW1lXG1hbnVmYWN0dXJlcl8QD2p1Y2VQbHVnaW5TdGF0ZVR0eXBlV3ZlcnNpb25UZGF0YRJDVlhUWFVudGl0bGVk0gwNDhFRMVEy0Q8QUTBVSW5wdXTRDxJWT3V0cHV0EkltUmVPEQYYVkMyIQ8GAAA8P3htbCB2ZXJzaW9uPSIxLjAiIGVuY29kaW5nPSJVVEYtOCI/PiA8cHJlc2V0IHByZXNldFBhdGg9IkZhY3RvcnkgTGlicmFyeS9TcHJpbmdzIEFtcHMgQ29tYmluZWQvNjM2IFNwcmluZyAtIFRhbmRlbSBTdGVyZW8iPjx2ZXJzaW9uPjEyMDwvdmVyc2lvbj48cGFyYW1zPjxwYXJhbSBpbmRleD0iMCIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMSIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMiIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMyIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iNCIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iNSIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iNiIgdmFsdWU9IjAuNSIvPjxwYXJhbSBpbmRleD0iNyIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iOCIgdmFsdWU9IjAuNSIvPjxwYXJhbSBpbmRleD0iOSIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMTAiIHZhbHVlPSIxLjAiLz48cGFyYW0gaW5kZXg9IjExIiB2YWx1ZT0iMC4wIi8+PHBhcmFtIGluZGV4PSIxMiIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMTMiIHZhbHVlPSIyMC4wIi8+PHBhcmFtIGluZGV4PSIxNCIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMTUiIHZhbHVlPSIwLjAiLz48cGFyYW0gaW5kZXg9IjE2IiB2YWx1ZT0iMS4wIi8+PHBhcmFtIGluZGV4PSIxNyIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMTgiIHZhbHVlPSIxLjAiLz48cGFyYW0gaW5kZXg9IjE5IiB2YWx1ZT0iMS4wIi8+PHBhcmFtIGluZGV4PSIyMCIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMjEiIHZhbHVlPSIxLjAiLz48cGFyYW0gaW5kZXg9IjIyIiB2YWx1ZT0iMS4wIi8+PHBhcmFtIGluZGV4PSIyMyIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMjQiIHZhbHVlPSIxLjAiLz48cGFyYW0gaW5kZXg9IjI1IiB2YWx1ZT0iMS4wIi8+PHBhcmFtIGluZGV4PSIyNiIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMjciIHZhbHVlPSIxLjAiLz48cGFyYW0gaW5kZXg9IjI4IiB2YWx1ZT0iMS4wIi8+PHBhcmFtIGluZGV4PSIyOSIgdmFsdWU9IjEuMCIvPjxwYXJhbSBpbmRleD0iMzAiIHZhbHVlPSIwLjAiLz48cGFyYW0gaW5kZXg9IjMxIiB2YWx1ZT0iMC4wIi8+PHBhcmFtIGluZGV4PSIzMiIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMzMiIHZhbHVlPSIwLjAiLz48cGFyYW0gaW5kZXg9IjM0IiB2YWx1ZT0iMC4wIi8+PHBhcmFtIGluZGV4PSIzNSIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMzYiIHZhbHVlPSIwLjAiLz48cGFyYW0gaW5kZXg9IjM3IiB2YWx1ZT0iMC4wIi8+PHBhcmFtIGluZGV4PSIzOCIgdmFsdWU9IjAuMCIvPjxwYXJhbSBpbmRleD0iMzkiIHZhbHVlPSIwLjAiLz48cGFyYW0gaW5kZXg9IjQwIiB2YWx1ZT0iMC4wIi8+PHBhcmFtIGluZGV4PSI0MSIgaW5kZXg9IjAuNSIvPjwvcGFyYW1zPjxmaWxlPkZhY3RvcnkgTGlicmFyeS9TcHJpbmdzIEFtcHMgQ29tYmluZWQvNjM2IFNwcmluZyAtIFRhbmRlbSBTdGVyZW8uY252eHdhdjwvZmlsZT48L3ByZXNldD4AEmF1ZngQAE8RAVwAAAAAAAAAAAAAACoAAAAwP4AAAAAAADE+zMzNAAAAMj8AAAAAAAAzAAAAAAAAADQAAAAAAAAANT8AAAAAAAA2PwAAAAAAADcAAAAAAAAAOD8AAAAAAAA5P0TEZgAABh8/AAAAAAAGIAAAAAAAAAYhAAAAAAAABiI/gAAAAAAGIwAAAAAAAAYkPwAAAAAABiU/gAAAAAAGJgAAAAAAAAYnPwAAAAAABig/RMRmAAAGPj9ExGYAAAY/P0TEZgAABkA/RMRmAAAGQT9ExGYAAAZCP0TEZgAABkM/RMRmAAAGRD9ExGYAAAZFP0TEZgAABkY/RMRmAAAGRz9ExGYAAAZdPwAAAAAABl4/AAAAAAAGXz8AAAAAAAZgPwAAAAAABmE/AAAAAAAGYj8AAAAAAAZjPwAAAAAABmQ/AAAAAAAGZT8AAAAAAAZmPwAAAAAABnw/AAAAAAAGfT8AAAAACAAZACEAJgAzAEAAUgBXAF8AZABpAHIAdwB5AHsAfgCAAIYAiQCQAJUGsQa2BrgAAAAAAAACAQAAAAAAAAAYAAAAAAAAAAAAAAAAAAAIGA==",
            options: .ignoreUnknownCharacters
        )
    )

    private static let defaultAux2Config = FXSlotConfiguration(
        builtInEffectRawValue: AuxEffectType.delay.rawValue,
        pluginName: "J37 (s)",
        componentDescription: AudioComponentDescriptorData(
            componentType: 1635083896,
            componentSubType: 1412642643,
            componentManufacturer: 1802721110
        ),
        fullStateData: Data(
            base64Encoded: "YnBsaXN0MDDYAQIDBAUGBwgJCgsTFBUWF1dzdWJ0eXBlVG5hbWVcZWxlbWVudC1uYW1lXG1hbnVmYWN0dXJlclR0eXBlV3ZlcnNpb25aV2F2ZXNfWFBzdFRkYXRhElQzN1NYVW50aXRsZWTSDA0OEVExUTLRDxBRMF5NYWluIElucHV0IEJ1c9EPEl8QD01haW4gT3V0cHV0IEJ1cxJrc1dWEmF1ZngQAE8RC5UAAAuVAAAABAAAAAFUMzdTc2V0QQAAC3VYUHN0PFByZXNldENodW5rWE1MVHJlZSB2ZXJzaW9uPSIyIj4KICAgIDxQcmVzZXQgTmFtZT0iIiBHZW5lcmljVHlwZT0iVEozNyI+CiAgICAgICAgPFByZXNldEhlYWRlcj4KICAgICAgICAgICAgPFBsdWdpbk5hbWU+SjM3PC9QbHVnaW5OYW1lPgogICAgICAgICAgICA8UGx1Z2luU3ViQ29tcD5UMzdTPC9QbHVnaW5TdWJDb21wPgogICAgICAgICAgICA8UGx1Z2luVmVyc2lvbj4xMi4wLjA8L1BsdWdpblZlcnNpb24+CiAgICAgICAgICAgIDxBY3RpdmVTZXR1cD5TRVRVUF9BPC9BY3RpdmVTZXR1cD4KICAgICAgICAgICAgPFJlYWRPbmx5PnRydWU8L1JlYWRPbmx5PgogICAgICAgIDwvUHJlc2V0SGVhZGVyPgogICAgICAgIDxQcmVzZXREYXRhIFNldHVwPSJTRVRVUF9BIj4KICAgICAgICAgICAgPFBhcmFtZXRlcnMgVHlwZT0iUmVhbFdvcmxkIj4qICogKiAqIDAgMSAwIDEyNC43OTk5OTk5OTk5OTk5OTcxNiA3IDAKMCAxIDAgMCAxIDAgMS42OTk5OTk5OTk5OTk5OTk5NTU2IDM4LjUgNi41CjEgMCAtMi4xMDAwMDAwMDAwMDAwMDAwODg4IDY4LjUgOS4xOTk5OTk5OTk5OTk5OTkyODk1IDEgMCAxLjE5OTk5OTk5OTk5OTk5OTk1NTYgMTA5LjQwMDAwMDAwMDAwMDAwNTY4CjEyLjA5OTk5OTk5OTk5OTk5OTY0NSAxIDAgLTAuODAwMDAwMDAwMDAwMDAwMDQ0NDEgMTUwLjUgMTIuMzAwMDAwMDAwMDAwMDAwNzExIDEgMCAwLjUKMTg1IDE2LjMwMDAwMDAwMDAwMDAwMDcxMSAxIDEgMCAxMjAwIDcgMSAwCjQuMDk5OTk5OTk5OTk5OTk5NjQ0NyAyNjE2LjQwMDAwMDAwMDAwMDA5MDkgMi43MDAwMDAwMDAwMDAwMDAxNzc2IDAgMSAwIDc1IDAuOTAwMDAwMDAwMDAwMDAwMDIyMiAxCjMgMCAyNTA3OC4wOTk5OTk5OTk5OTg1NDUgMSAxIDcgLTEwIDYwMzQuODAwMDAwMDAwMDAwMTgxOSAwLjUKMSAyIDAgMTE5OTYuMjk5OTk5OTk5OTk5MjcyIDcgLTcuNTk5OTk5OTk5OTk5OTk5NjQ0NyAzIDEwIDAKMCAxIDIgLTEyIDUxMDAgMS4xMDAwMDAwMDAwMDAwMDAwODg4IDEgMyA2CjI3MTAwIDkgMSAwIC03IDkwNiAxLjY5OTk5OTk5OTk5OTk5OTk1NTYgMSAxCjggMTc3IDEgLTYzLjUgLTE0MCAxIDQgMCA2MC4zOTk5OTk5OTk5OTk5OTg1NzkKMC45MDAwMDAwMDAwMDAwMDAwMjIyIDEgMyAwIDEzMC41OTk5OTk5OTk5OTk5OTQzMiAxLjE5OTk5OTk5OTk5OTk5OTk1NTYgNTAgMC42OTk5OTk5OTk5OTk5OTk5NTU1OSAtODMKKiAxICogMSAqIDEgKiAwIDAKMCAwIDEgMyAwIDI1MDc4LjA5OTk5OTk5OTk5ODU0NSAxIDAgMQowIDc1IDQuNSAxIDcgNyA2MDM0LjgwMDAwMDAwMDAwMDE4MTkgMC41IDEKMCAtMyAyNjE2LjQwMDAwMDAwMDAwMDA5MDkgMi43MDAwMDAwMDAwMDAwMDAxNzc2IDAgMSAqIDEgMjEuNQoxIDE5LjA1MDAwMDAwMDAwMDAwMDcxMSAtMTAwIC0xIC01MyAyLjE4MDAwMDAwMDAwMDAwMDE1OTkgMCAtNDAgMAowIDAgMSAtOTAgMTAgMSAwLjgwMDAwMDAwMDAwMDAwMDA0NDQxIDEgMS4xOTk5OTk5OTk5OTk5OTk5NTU2CjEgMTAgMiAxIDAgMCAxIDAgMAowLjcwMDAwMDAwMDAwMDAwMDA2NjYxIDAgMTYgMjEzNTcgMSAxIDE4ICogKgoxICogKiAqICogLTI0IDAgMCAxOS4wNTAwMDAwMDAwMDAwMDA3MTEKMCAtMSAwIDAgMi4xODAwMDAwMDAwMDAwMDAxNTk5IC01MyA0MCA0MCAtMi4zODM3MjgxNTQzODQxNzMwNzAyCi0yLjM4MzcyODE1NDM4NDE3MzA3MDIgMCAzMzQgMzM0IDEgKiAqICogKgoqIC0xNDAgNTEgMCAxIDAgMCA8L1BhcmFtZXRlcnM+CiAgICAgICAgPC9QcmVzZXREYXRhPgogICAgICAgIDxQcmVzZXREYXRhIFNldHVwPSJTRVRVUF9CIj4KICAgICAgICAgICAgPFBhcmFtZXRlcnMgVHlwZT0iUmVhbFdvcmxkIj4qICogKiAqIDAgMSAwIDEyNC43OTk5OTk5OTk5OTk5OTcxNiA3IDAKMCAxIDAgMCAwIDEgMCAxMjQuNzk5OTk5OTk5OTk5OTk3MTYgNwowIDAgMCAxMjQuNzk5OTk5OTk5OTk5OTk3MTYgNyAwIDAgMCAyMDA2CjcgMCAyIDAgODAwNS44MDAwMDAwMDAwMDAxODE5IDcgMCAyIDAKODAwNS44MDAwMDAwMDAwMDAxODE5IDcgMCAyIDAKODAwNS44MDAwMDAwMDAwMDAxODE5IDcgMCAyCjAgODAwNS44MDAwMDAwMDAwMDAxODE5IDcgMCAyIDAgODAwNS44MDAwMDAwMDAwMDAxODE5IDcgMAoyIDAgODAwNS44MDAwMDAwMDAwMDAxODE5IDcgMCAyIDAgODAwNS44MDAwMDAwMDAwMDAxODE5IDcKMSAyIDAgMTE5OTYuMjk5OTk5OTk5OTk5MjcyIDcgMCAwIDEgMAowIDAgMSAwIDEyNC43OTk5OTk5OTk5OTk5OTcxNiA3IDAgMCAwCjEyNC43OTk5OTk5OTk5OTk5OTcxNiA3IDAgMCAwIDEyNC43OTk5OTk5OTk5OTk5OTcxNiA3IDAgMAowIDEyNC43OTk5OTk5OTk5OTk5OTcxNiA3IC0xNDAgLTE0MCAwIDEgMCAxMjQuNzk5OTk5OTk5OTk5OTk3MTYKNyAwIDAgMCAxMjQuNzk5OTk5OTk5OTk5OTk3MTYgNyA2MCAwLjUgLTE0MAoqIDAgKiAwICogMCAqIDAgMAowIDAgMCAxIDAgMTI0Ljc5OTk5OTk5OTk5OTk5NzE2IDcgMCAxCjAgMTI0Ljc5OTk5OTk5OTk5OTk5NzE2IDcgMCAxIDAgMTI0Ljc5OTk5OTk5OTk5OTk5NzE2IDcgMAoxIDAgMTI0Ljc5OTk5OTk5OTk5OTk5NzE2IDcgMCAwICogMCAyMC4wMTAwMDAwMDAwMDAwMDE1NjMKMC43MDAwMDAwMDAwMDAwMDAwNjY2MSAwLjAxMDAwMDAwMDAwMDAwMDAwMDIwOCAtMTAwIC0xMjAgLTEwMCAyIDAgLTM5Ljk2OTk5OTk5OTk5OTk5ODg2MyAwCjAgMCAwIC0xNDAgNTAwMSAxIDAuNzAwMDAwMDAwMDAwMDAwMDY2NjEgMSAwLjcwMDAwMDAwMDAwMDAwMDA2NjYxCjAgMTAgMiAxIDAgMCAxIDAgLTkKOSAxIDE2IDIxMzU3IDAgMCAxOCAqICoKMSAqICogKiAqIC0yNCAwIDAgMAowIC0xMjAgMCAwIDUwIC0xMDAgMCAwIC00MAotNDAgMCAxODQgMTg0IDEgKiAqICogKgoqIC0xNDAgNTEgMCAxIDAgMCA8L1BhcmFtZXRlcnM+CiAgICAgICAgPC9QcmVzZXREYXRhPgogICAgPC9QcmVzZXQ+CjwvUHJlc2V0Q2h1bmtYTUxUcmVlPgoAAAAATxDkAAAAAAAAAAAAAAAbAAAAAD+AAAAAAAABAAAAAAAAAAI/gAAAAAAAA0AAAAAAAAAEP4AAAAAAAAUAAAAAAAAABkP6AAAAAAAHQ/oAAAAAAAhD+gAAAAAACUP6AAAAAAAKQ/qOOgAAAAsAAAAAAAAADEQCI44AAAANAAAAAAAAAA5EegAAAAAADz+AAAAAAAAQAAAAAAAAABFDyMmTAAAAEgAAAAAAAAATAAAAAAAAABREPMAAAAAAFQAAAAAAAAAWQya+vgAAABcAAAAAAAAAGEK3F3AAAAAZAAAAAAAAABo/gAAAAAgAGQAhACYAMwBAAEUATQBYAF0AYgBrAHAAcgB0AHcAeQCIAIsAnQCiAKcAqQxCAAAAAAAAAgEAAAAAAAAAGAAAAAAAAAAAAAAAAAAADSk=",
            options: .ignoreUnknownCharacters
        )
    )

    private static let defaultMasterConfig = FXSlotConfiguration(
        builtInEffectRawValue: AuxEffectType.reverb.rawValue,
        pluginName: "L1+ Ultramaximizer (s)",
        componentDescription: AudioComponentDescriptorData(
            componentType: 1635083896,
            componentSubType: 1279872305,
            componentManufacturer: 1802721110
        ),
        fullStateData: Data(
            base64Encoded: "YnBsaXN0MDDYAQIDBAUGBwgJCgsMDRUWF1xtYW51ZmFjdHVyZXJUdHlwZVRuYW1lV3N1YnR5cGVcZWxlbWVudC1uYW1lV3ZlcnNpb25UZGF0YVpXYXZlc19YUHN0EmtzV1YSYXVmeFhVbnRpdGxlZBJMSU0x0g4PEBNRMVEy0RESUTBeTWFpbiBJbnB1dCBCdXPRERRfEA9NYWluIE91dHB1dCBCdXMQAE8QXAAAAAAAAAAAAAAACgAAAABDyAAAAAAAAUR6AAAAAAACRHoAAAAAAANEegAAAAAABERgwAAAAAAFAAAAAAAAAAY/gAAAAAAABz+AAAAAAAAIAAAAAAAAAAkAAAAATxECyAAAAsgAAAAEAAAAAUxJTTFzZXRBAAACqFhQc3Q8UHJlc2V0Q2h1bmtYTUxUcmVlIHZlcnNpb249IjIiPgogICAgPFByZXNldCBOYW1lPSIiIEdlbmVyaWNUeXBlPSJMMSAgIj4KICAgICAgICA8UHJlc2V0SGVhZGVyPgogICAgICAgICAgICA8UGx1Z2luTmFtZT5MMTwvUGx1Z2luTmFtZT4KICAgICAgICAgICAgPFBsdWdpblN1YkNvbXA+TElNMTwvUGx1Z2luU3ViQ29tcD4KICAgICAgICAgICAgPFBsdWdpblZlcnNpb24+MTIuMC4wPC9QbHVnaW5WZXJzaW9uPgogICAgICAgICAgICA8QWN0aXZlU2V0dXA+U0VUVVBfQTwvQWN0aXZlU2V0dXA+CiAgICAgICAgICAgIDxSZWFkT25seT50cnVlPC9SZWFkT25seT4KICAgICAgICA8L1ByZXNldEhlYWRlcj4KICAgICAgICA8UHJlc2V0RGF0YSBTZXR1cD0iU0VUVVBfQSI+CiAgICAgICAgICAgIDxQYXJhbWV0ZXJzIFR5cGU9IlJlYWxXb3JsZCI+MSAtMyAwICogKiAqICogKiAwIDAKMCAxIDEgMCAwICogMjUwIDwvUGFyYW1ldGVycz4KICAgICAgICA8L1ByZXNldERhdGE+CiAgICAgICAgPFByZXNldERhdGEgU2V0dXA9IlNFVFVQX0IiPgogICAgICAgICAgICA8UGFyYW1ldGVycyBUeXBlPSJSZWFsV29ybGQiPjEgMCAwICogKiAqICogKiAwIDAKMCAxIDEgMCAwICogMjUwIDwvUGFyYW1ldGVycz4KICAgICAgICA8L1ByZXNldERhdGE+CiAgICA8L1ByZXNldD4KPC9QcmVzZXRDaHVua1hNTFRyZWU+CgAAAAAACAAZACYAKwAwADgARQBNAFIAXQBiAGcAcAB1AHoAfAB+AIEAgwCSAJUApwCpAQgAAAAAAAACAQAAAAAAAAAYAAAAAAAAAAAAAAAAAAAD1A==",
            options: .ignoreUnknownCharacters
        )
    )

    init() {
        self.masterLeftMeter = masterLeftMeterAccumulator.model
        self.masterRightMeter = masterRightMeterAccumulator.model

        latencyCriticalActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
            reason: "Live multi-track stem audio playback and real-time AU FX processing"
        )

        _ = PerfLogger.shared
        coreAudioMonitor.start()
        mainThreadWatchdog.start()

        PerfLogger.shared.withContext("startup") {
            setupChannels()
            observeChannelStates()
            initializeDefaultEffectPresets()
            setupAudioEngineRouting()
            observeAudioEngineConfigurationChanges()
            startEngine()
            scanAndLoadInitialStemPack()
            refreshAux2ParameterBindings()
            if ProcessInfo.processInfo.environment["LSP_SKIP_STARTUP_FX"] == "1" {
                // Test A/B prestazioni: avvio senza plugin AU di default
                // (L1+, Convology XT, J37) per capire se gli stalli del
                // main thread arrivano dai plugin di terze parti.
                PerfLogger.shared.log("[STARTUP FX] Plugin di default saltati (LSP_SKIP_STARTUP_FX=1)")
            } else {
                loadDefaultStartupPlugins()
            }
            setupMIDI()
            setupMeterTimer()
        }
    }

    deinit {
        shutdown()
    }

    func shutdown() {
        persistMasterFX()
        if let activity = latencyCriticalActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyCriticalActivity = nil
        }
        mainThreadWatchdog.stop()
        coreAudioMonitor.stop()
        meterTimer?.invalidate()
        meterTimer = nil

        removeMasterMeterTap()
        sessionRecorder.stopAndWait()
        stemSeparator.shutdown()
        for channel in channels {
            channel.removeMeterTap()
        }

        clearAux2ParameterObserver()
        pluginWindowManager.closeAll()

        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }

        if engine.isRunning {
            engine.stop()
        }

        for src in connectedMIDISources {
            if midiInputPort != 0 {
                MIDIPortDisconnectSource(midiInputPort, src)
            }
        }
        connectedMIDISources.removeAll()

        if midiInputPort != 0 {
            MIDIPortDispose(midiInputPort)
            midiInputPort = 0
        }

        let oldOutputPort = midiOutputPort
        midiOutputPort = 0
        midiDestination = 0
        midiOutputQueue.sync {}

        if oldOutputPort != 0 {
            MIDIPortDispose(oldOutputPort)
        }

        if midiClient != 0 {
            MIDIClientDispose(midiClient)
            midiClient = 0
        }
    }

    private func initializeDefaultEffectPresets() {
        aux1FXNode = makeAuxEffectNode(for: aux1EffectType, aux: 1)
        aux2FXNode = makeAuxEffectNode(for: aux2EffectType, aux: 2)
    }

    private func loadDefaultStartupPlugins() {
        let masterReqID = UUID()
        let aux1ReqID = UUID()
        let aux2ReqID = UUID()
        masterPluginLoadRequestID = masterReqID
        aux1PluginLoadRequestID = aux1ReqID
        aux2PluginLoadRequestID = aux2ReqID

        let startupPackGen = packLoadGeneration
        // Master FX: l'ultimo salvato dall'app (anche "nessuno"); se non c'è
        // ancora niente di salvato si usa il default L1+.
        let persistedMaster = Self.loadPersistedMasterFX()
        let masterConfig: FXSlotConfiguration? = persistedMaster.map { $0.config } ?? Self.defaultMasterConfig
        let usesDefaultMaster = (persistedMaster == nil)
        // AUX: default scelti in Settings, altrimenti quelli di fabbrica.
        ensureDefaultPadFXLoaded()
        let aux1Config = defaultAux1FX ?? Self.defaultAux1Config
        let aux2Config = defaultAux2FX ?? Self.defaultAux2Config
        let usesFactoryAux2 = (defaultAux2FX == nil)

        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let group = DispatchGroup()
        let lock = NSLock()
        var masterCandidate: InstantiatedPluginCandidate?
        var aux1Candidate: InstantiatedPluginCandidate?
        var aux2Candidate: InstantiatedPluginCandidate?

        beginPluginLoadIfNeeded(
            config: masterConfig,
            currentCustomNode: masterFXNode,
            engineSampleRate: engineSampleRate,
            group: group
        ) { candidate in
            lock.lock()
            masterCandidate = candidate
            lock.unlock()
        }

        beginPluginLoadIfNeeded(
            config: aux1Config,
            currentCustomNode: aux1CustomFXNode,
            engineSampleRate: engineSampleRate,
            group: group
        ) { candidate in
            lock.lock()
            aux1Candidate = candidate
            lock.unlock()
        }

        beginPluginLoadIfNeeded(
            config: aux2Config,
            currentCustomNode: aux2CustomFXNode,
            engineSampleRate: engineSampleRate,
            group: group
        ) { candidate in
            lock.lock()
            aux2Candidate = candidate
            lock.unlock()
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self,
                  self.packLoadGeneration == startupPackGen else {
                return
            }

            self.isMasterStartupResolved = true
            let masterCanApply =
                self.masterPluginLoadRequestID == masterReqID &&
                self.masterFXNode == nil
            let aux1CanApply =
                self.aux1PluginLoadRequestID == aux1ReqID &&
                self.aux1CustomFXNode == nil
            let aux2CanApply =
                self.aux2PluginLoadRequestID == aux2ReqID &&
                self.aux2CustomFXNode == nil

            var resolvedMaster: (AVAudioUnit, String, AVAudioFormat, AVAudioFormat, Data?)?
            if masterCanApply,
               let candidate = masterCandidate,
               let audioUnit = candidate.audioUnit,
               let inFmt = candidate.inputFormat,
               let outFmt = candidate.outputFormat {
                resolvedMaster = (
                    audioUnit,
                    candidate.pluginName,
                    inFmt,
                    outFmt,
                    masterConfig?.fullStateData
                )
            } else if masterCanApply, let err = masterCandidate?.errorMessage {
                print("[STARTUP FX] MASTER skip: \(err)")
            }

            var resolvedAux1: (AVAudioUnit, String, AVAudioFormat, AVAudioFormat, Data?)?
            if aux1CanApply,
               let candidate = aux1Candidate,
               let audioUnit = candidate.audioUnit,
               let inFmt = candidate.inputFormat,
               let outFmt = candidate.outputFormat {
                resolvedAux1 = (
                    audioUnit,
                    candidate.pluginName,
                    inFmt,
                    outFmt,
                    aux1Config.fullStateData
                )
            } else if aux1CanApply, let err = aux1Candidate?.errorMessage {
                print("[STARTUP FX] AUX1 skip: \(err)")
            }

            var resolvedAux2: (AVAudioUnit, String, AVAudioFormat, AVAudioFormat, Data?)?
            if aux2CanApply,
               let candidate = aux2Candidate,
               let audioUnit = candidate.audioUnit,
               let inFmt = candidate.inputFormat,
               let outFmt = candidate.outputFormat {
                resolvedAux2 = (
                    audioUnit,
                    candidate.pluginName,
                    inFmt,
                    outFmt,
                    aux2Config.fullStateData
                )
            } else if aux2CanApply, let err = aux2Candidate?.errorMessage {
                print("[STARTUP FX] AUX2 skip: \(err)")
            }

            // Default scelto tra gli effetti built-in: nessun plugin da istanziare.
            let aux1UsesBuiltIn = aux1CanApply && aux1Config.componentDescription == nil
            let aux2UsesBuiltIn = aux2CanApply && aux2Config.componentDescription == nil

            guard resolvedMaster != nil ||
                    resolvedAux1 != nil ||
                    resolvedAux2 != nil ||
                    aux1UsesBuiltIn ||
                    aux2UsesBuiltIn else {
                return
            }

            if resolvedMaster != nil {
                self.pluginWindowManager.closeWindow(for: .master)
            }
            if resolvedAux1 != nil {
                self.pluginWindowManager.closeWindow(for: .aux1)
            }
            if resolvedAux2 != nil {
                self.pluginWindowManager.closeWindow(for: .aux2)
            }

            let resumePlayback = self.isPlaying
            self.performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
                if let rM = resolvedMaster {
                    self.masterFXNode = rM.0
                    self.masterFXInputFormat = rM.2
                    self.masterFXOutputFormat = rM.3
                    self.masterPluginName = rM.1
                    self.masterPluginError = nil
                    self.applyFullState(rM.4, to: rM.0, parameterValues: masterConfig?.parameterValues)
                    if usesDefaultMaster,
                       let defaultDesc = Self.defaultMasterConfig.componentDescription,
                       self.descriptorMatches(rM.0, defaultDesc) {
                        self.applyL1UltramaximizerCustomDefaults(to: rM.0)
                    }
                    print("[STARTUP FX] MASTER \(usesDefaultMaster ? "default" : "salvato") caricato: \(rM.1)")
                }

                if let r1 = resolvedAux1 {
                    self.aux1CustomFXNode = r1.0
                    self.aux1CustomInputFormat = r1.2
                    self.aux1CustomOutputFormat = r1.3
                    self.aux1PluginName = r1.1
                    self.aux1PluginError = nil
                    self.applyFullState(r1.4, to: r1.0, parameterValues: aux1Config.parameterValues)
                    print("[STARTUP FX] AUX1 default caricato: \(r1.1)")
                } else if aux1UsesBuiltIn {
                    self.applyResolvedSlotPlan(
                        self.resolveSlotPlan(
                            config: aux1Config,
                            currentBuiltInType: self.aux1EffectType,
                            currentCustomNode: nil,
                            candidate: nil
                        ),
                        slot: .aux1
                    )
                }

                if let r2 = resolvedAux2 {
                    self.aux2CustomFXNode = r2.0
                    self.aux2CustomInputFormat = r2.2
                    self.aux2CustomOutputFormat = r2.3
                    self.aux2PluginName = r2.1
                    self.aux2PluginError = nil
                    self.applyFullState(r2.4, to: r2.0, parameterValues: aux2Config.parameterValues)
                    if usesFactoryAux2 {
                        self.applyJ37CustomDefaults(to: r2.0)
                    }
                    print("[STARTUP FX] AUX2 default caricato: \(r2.1)")
                } else if aux2UsesBuiltIn {
                    self.applyResolvedSlotPlan(
                        self.resolveSlotPlan(
                            config: aux2Config,
                            currentBuiltInType: self.aux2EffectType,
                            currentCustomNode: nil,
                            candidate: nil
                        ),
                        slot: .aux2
                    )
                }
            }

            if resolvedAux2 != nil || aux2UsesBuiltIn {
                self.refreshAux2ParameterBindings()
                if usesFactoryAux2 {
                    self.applyDefaultDelayTempoToAux2()
                } else {
                    self.syncChannel8KnobsFromAux2Parameters()
                }
            }
        }
    }

    private func installMasterMeterTap() {
        guard !isMasterMeterTapInstalled else { return }

        // I LED master leggono direttamente l'uscita del plugin Master FX
        // (post-maximizer), senza passare dagli adattatori e dal post-mixer:
        // l'uscita di masterPostFXMixer è nel formato del dispositivo audio
        // (può avere più di 2 canali) e il mixer può attenuare L/R rispetto
        // a quello che segna l'uscita del plugin.
        let tapNode: AVAudioNode
        if let masterNode = masterFXNode, masterNode.engine === engine {
            tapNode = masterNode
        } else if engine.mainMixerNode.engine != nil {
            tapNode = engine.mainMixerNode
        } else {
            return
        }

        let leftAcc = masterLeftMeterAccumulator
        let rightAcc = masterRightMeterAccumulator
        let glitchTracker = masterTapGlitchTracker
        let recorder = sessionRecorder
        glitchTracker.resetTiming()

        tapNode.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: nil
        ) { [weak tapNode] buffer, when in
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0,
                  let channelData = buffer.floatChannelData else {
                return
            }

            recorder.process(buffer, at: when, from: tapNode)

            let channelCount = Int(buffer.format.channelCount)
            var overallPeak: Float = 0.0
            if channelCount >= 1 {
                var leftPeak: Float = 0.0
                vDSP_maxmgv(channelData[0], 1, &leftPeak, vDSP_Length(frameCount))
                leftAcc.recordAudioThreadPeak(leftPeak)
                overallPeak = leftPeak

                if channelCount >= 2 {
                    var rightPeak: Float = 0.0
                    vDSP_maxmgv(channelData[1], 1, &rightPeak, vDSP_Length(frameCount))
                    rightAcc.recordAudioThreadPeak(rightPeak)
                    if !rightPeak.isFinite || rightPeak > overallPeak {
                        overallPeak = rightPeak
                    }
                } else {
                    rightAcc.recordAudioThreadPeak(leftPeak)
                }
            }

            glitchTracker.recordTapObservation(
                peakLinear: overallPeak,
                frameCount: frameCount,
                sampleRate: buffer.format.sampleRate,
                when: when
            )
        }

        masterMeterTapNode = tapNode
        isMasterMeterTapInstalled = true
    }

    private func removeMasterMeterTap() {
        guard isMasterMeterTapInstalled else { return }
        if let tapNode = masterMeterTapNode, tapNode.engine != nil {
            tapNode.removeTap(onBus: 0)
        }
        masterMeterTapNode = nil
        isMasterMeterTapInstalled = false
        masterLeftMeterAccumulator.resetPending()
        masterRightMeterAccumulator.resetPending()
        masterTapGlitchTracker.resetTiming()
    }

    /// In Live-Set, o senza tracce caricate, registra da subito quello che esce.
    /// In Prepare fa un bounce: riparte da solo dal tempo zero.
    func toggleSessionRecording() {
        if sessionRecorder.isRecording {
            sessionRecorder.stop()
        } else if operatingMode == .prepare && hasAnyLoadedStem {
            startAlignedRecording()
        } else {
            startEngine()
            sessionRecorder.start()
        }
    }

    /// Fa partire le tracce da zero e registra un file il cui primo campione
    /// coincide con l'inizio dei file originali.
    private func startAlignedRecording() {
        guard !isLoadingPack else {
            sessionRecorder.reportCannotStart("REC: attendi la fine del caricamento")
            return
        }

        for channel in channels {
            channel.clearPausedPosition()
        }

        startLoadedChannelsSynchronously { startHostTime in
            let latency = self.masterOutputLatencySeconds()
            print(String(format: "[REC] Ritardo dei plugin compensato: %.2f ms", latency * 1000))
            self.sessionRecorder.start(alignment: SessionAlignment(
                zeroHostSeconds: AVAudioTime.seconds(forHostTime: startHostTime) + latency,
                leadingSilenceSeconds: self.activePackTrimSeconds
            ))
        }

        if !sessionRecorder.isRecording {
            sessionRecorder.reportCannotStart("REC: riproduzione non avviata")
        }
    }

    /// Ritardo dei plugin dalle tracce all'uscita master. L'engine non lo
    /// compensa: fra le tracce attive con ritardi diversi vale il minore.
    private func masterOutputLatencySeconds() -> Double {
        func latency(_ node: AVAudioUnit?) -> Double {
            guard let value = node?.auAudioUnit.latency, value.isFinite, value > 0 else { return 0 }
            return value
        }

        let channelLatencies = channels.prefix(6)
            .filter { $0.totalTimelineFramesCount > 0 && !$0.isMuted }
            .map { channel in
                (channel.isPreInsertActive ? latency(channel.preInsertFXNode) : 0)
                    + (channel.isInsertActive ? latency(channel.insertFXNode) : 0)
            }
        return (channelLatencies.min() ?? 0) + latency(masterFXNode)
    }

    private func setupMeterTimer() {
        meterTimer?.invalidate()
        lastMeterTimerTicks = 0
        uiTimerTickCounter = 0
        let timer = Timer(
            timeInterval: 1.0 / 30.0,
            repeats: true
        ) { [weak self] _ in
            guard let self = self else { return }

            // In Live Set la GUI e' secondaria (durante il mix non si guarda):
            // knob/fader a schermo a ~15 Hz invece di 30, meter a ~7.5 Hz
            // invece di 15. Meno lavoro sul main thread = piu' margine per
            // audio e MIDI. In Prepare resta tutto com'era.
            let isLiveSet = self.operatingMode == .liveSet
            self.uiTimerTickCounter &+= 1
            let tick = self.uiTimerTickCounter

            if !isLiveSet || (tick & 1) == 0 {
                for channel in self.channels {
                    channel.flushPendingUIPublishIfNeeded()
                }
            }

            let meterTickMask = isLiveSet ? 3 : 1
            guard (tick & meterTickMask) == 0 else {
                return
            }

            let tickStart = HostTimeClock.nowTicks()
            if self.lastMeterTimerTicks != 0 {
                let dtMs = HostTimeClock.milliseconds(from: self.lastMeterTimerTicks, to: tickStart)
                // Main thread in ritardo (anche per il rendering SwiftUI dei
                // meter, che avviene dopo il tick): rallenta i meter.
                // Soglie relative all'intervallo atteso (66.7 ms in
                // Prepare, 133 ms in Live Set).
                let expectedMs = isLiveSet ? 133.3 : 66.7
                if dtMs >= expectedMs + 53.0 {
                    self.meterSkipTicks = max(self.meterSkipTicks, 2)
                }
                if dtMs >= expectedMs + 183.0 {
                    PerfLogger.shared.log(String(
                        format: "[LAG TIMER] meterTimer ritardo=%.1f ms (atteso ~%.1fms, contesto: %@)",
                        dtMs,
                        expectedMs,
                        PerfLogger.shared.currentContext
                    ))
                }
            }
            self.lastMeterTimerTicks = tickStart

            guard self.engine.isRunning,
                  !self.isReconfiguringAudioGraph else {
                return
            }

            // Priorita' all'audio: i meter sono secondari.
            // - finestra non visibile: nessun aggiornamento grafico;
            // - tick precedente lento: salta qualche tick (i picchi restano
            //   accumulati in modo atomico e verranno mostrati al tick dopo)
            //   (la diagnostica dei tap invece gira sempre).
            var updateMeters = true
            if self.meterSkipTicks > 0 {
                self.meterSkipTicks -= 1
                updateMeters = false
            } else if !NSApp.occlusionState.contains(.visible) {
                updateMeters = false
            }

            let now = CFAbsoluteTimeGetCurrent()
            if updateMeters {
                for channel in self.channels {
                    channel.updateMeterSnapshot(now: now)
                }
                self.masterLeftMeterAccumulator.updateSnapshot(now: now)
                self.masterRightMeterAccumulator.updateSnapshot(now: now)
            } else {
                for channel in self.channels {
                    channel.flushTapDiagnostics()
                }
            }

            self.masterTapGlitchTracker.flushAndLogIfNeeded(nowTicks: tickStart)

            let execMs = HostTimeClock.milliseconds(from: tickStart)
            if execMs >= 8.0 {
                self.meterSkipTicks = execMs >= 25.0 ? 4 : 1
            }
            if execMs >= 25.0 {
                PerfLogger.shared.log(String(
                    format: "[LAG TIMER] meterTimer exec=%.1f ms",
                    execMs
                ))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func observeAudioEngineConfigurationChanges() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self = self,
                  !self.isReconfiguringAudioGraph else {
                return
            }

            print("[AUDIO ENGINE] Rilevato cambio configurazione audio/dispositivo.")

            self.performAudioGraphUpdate(resumeIfPlaying: self.isPlaying) {
                // Ricostruzione pura per adattarsi al nuovo dispositivo/sample rate.
            }
        }
    }

    // MARK: - Canali e Routing Audio

    private func setupChannels() {
        let channelNames = [
            "Drum",
            "Bass",
            "Musica",
            "Voce",
            "Sampler?",
            "Sampler?",
            "Aux 1 Return",
            "Aux 2 Return"
        ]

        channels = channelNames.enumerated().map { index, name -> AudioChannelStrip in
            let channel = AudioChannelStrip(index: index, roleName: name)
            channel.setFaderCurve(faderCurve)
            return channel
        }
        applyInsertBypassPolicy()
    }

    private func connectChannelGraph(_ channel: AudioChannelStrip) {
        var nodes: [AVAudioNode] = [
            channel.player,
            channel.eqNode,
            channel.muteGateMixer,
            channel.faderMixerNode,
            channel.filterNode,
            channel.aux1SendNode,
            channel.aux2SendNode
        ]

        if let preInsertNode = channel.preInsertFXNode {
            nodes.append(channel.preInsertInputAdapter)
            nodes.append(preInsertNode)
            nodes.append(channel.preInsertOutputAdapter)
        }

        if let insertNode = channel.insertFXNode {
            nodes.append(channel.insertInputAdapter)
            nodes.append(insertNode)
            nodes.append(channel.insertOutputAdapter)
            nodes.append(channel.insertDryAdapter)
        }

        if channel.hasAuxFXInStrip {
            nodes.append(channel.returnGainNode)
        }

        for node in nodes where node.engine !== engine {
            engine.attach(node)
        }

        // CH7 (ritorno AUX1): send AUX1 -> Gain -> Mute -> Filtro -> [FX AUX]
        // -> EQ -> (PAD) -> Volume. L'ingresso del Gain e i collegamenti
        // Filtro -> FX AUX -> EQ sono fatti in rebuildFullAudioGraph.
        let isReturn = channel.hasAuxFXInStrip
        if isReturn {
            engine.connect(
                channel.returnGainNode,
                to: channel.muteGateMixer,
                format: stereoFormat
            )
            engine.connect(
                channel.muteGateMixer,
                to: channel.filterNode,
                format: stereoFormat
            )
        }

        // I canali 1–6 hanno una sorgente Player.
        if channel.index < 6 {
            engine.connect(
                channel.player,
                to: channel.eqNode,
                format: stereoFormat
            )
        }

        connectPreInsertStage(channel)
        connectInsertStage(channel)

        // CH1-6 e CH8: Fader Volume -> Filtro live -> Main + AUX1/AUX2.
        // Il filtro (Row 3) sta dopo l'Insert Pad FX: filtra anche la coda del PAD.
        // CH7: il filtro sta prima dell'FX AUX, l'uscita e' il fader.
        if !isReturn {
            engine.connect(
                channel.faderMixerNode,
                to: channel.filterNode,
                format: stereoFormat
            )
        }
        let stripOutputNode: AVAudioNode = isReturn
            ? channel.faderMixerNode
            : channel.filterNode

        let mainMixerBus = AVAudioNodeBus(channel.index)
        var faderDestinations = [
            AVAudioConnectionPoint(
                node: engine.mainMixerNode,
                bus: mainMixerBus
            )
        ]

        if channel.index < 6 {
            faderDestinations.append(
                AVAudioConnectionPoint(
                    node: channel.aux1SendNode,
                    bus: 0
                )
            )

            faderDestinations.append(
                AVAudioConnectionPoint(
                    node: channel.aux2SendNode,
                    bus: 0
                )
            )
        } else if channel.index == 6 {
            // CH7: mandata AUX2.
            faderDestinations.append(
                AVAudioConnectionPoint(
                    node: channel.aux2SendNode,
                    bus: 0
                )
            )
        }

        engine.connect(
            stripOutputNode,
            to: faderDestinations,
            fromBus: 0,
            format: stereoFormat
        )

        // AUX dei canali 1–6 e feedback CH7 -> AUX2.
        if channel.index < 6 {
            engine.connect(
                channel.aux1SendNode,
                to: aux1FXMixer,
                format: stereoFormat
            )

            engine.connect(
                channel.aux2SendNode,
                to: aux2FXMixer,
                format: stereoFormat
            )

        } else if channel.index == 6 {
            // CH7 (ritorno FX1) -> AUX2, collegamento diretto: il grafo resta
            // aciclico (AUX2 rientra in CH8, che non ha mandate), quindi non
            // serve piu' il bridge sink/source (ritardo, underrun, soft-limit).
            engine.connect(
                channel.aux2SendNode,
                to: aux2FXMixer,
                format: stereoFormat
            )
        }

        // Ripristino livelli e bypass stato Insert FX.
        channel.syncAudioNodeVolumes()
    }

    /// Collega EQ -> (Pre-Insert) -> stadio successivo del canale.
    private func connectPreInsertStage(_ channel: AudioChannelStrip) {
        let isReturn = channel.hasAuxFXInStrip

        // EQ -> (Pre-Insert Top ->) Mute Gate (CH1-6 e CH8; CH8 riceve il ritorno FX2 su eqNode).
        // CH7: EQ (uscita dell'FX AUX) -> (Pre-Insert ->) stadio PAD/Volume.
        if let preNode = channel.preInsertFXNode {
            let preInFmt = channel.preInsertInputFormat
                ?? validatedPluginFormat(preNode.inputFormat(forBus: 0))
            let preOutFmt = channel.preInsertOutputFormat
                ?? validatedPluginFormat(preNode.outputFormat(forBus: 0))

            engine.connect(
                channel.eqNode,
                to: channel.preInsertInputAdapter,
                format: stereoFormat
            )
            engine.connect(
                channel.preInsertInputAdapter,
                to: preNode,
                format: preInFmt
            )
            engine.connect(
                preNode,
                to: channel.preInsertOutputAdapter,
                format: preOutFmt
            )
            if !isReturn {
                engine.connect(
                    channel.preInsertOutputAdapter,
                    to: channel.muteGateMixer,
                    format: stereoFormat
                )
            }
        } else if !isReturn {
            engine.connect(
                channel.eqNode,
                to: channel.muteGateMixer,
                format: stereoFormat
            )
        }
    }

    /// Collega lo stadio Insert Pad FX del canale fino al Fader Mixer.
    private func connectInsertStage(_ channel: AudioChannelStrip) {
        let isReturn = channel.hasAuxFXInStrip

        // Sorgente dello stadio PAD/Volume: Mute Gate (CH1-6, CH8), EQ/Pre-Insert (CH7).
        let insertStageSource: AVAudioNode
        if isReturn {
            insertStageSource = channel.preInsertFXNode != nil
                ? channel.preInsertOutputAdapter
                : channel.eqNode
        } else {
            insertStageSource = channel.muteGateMixer
        }

        // Routing seriale Insert FX (pre-fader e pre-AUX):
        // sorgente -> (insertInputAdapter -> insertFXNode -> insertOutputAdapter ->) Fader Mixer
        if let insertNode = channel.insertFXNode {
            let inFmt = channel.insertInputFormat
                ?? validatedPluginFormat(insertNode.inputFormat(forBus: 0))
            let outFmt = channel.insertOutputFormat
                ?? validatedPluginFormat(insertNode.outputFormat(forBus: 0))

            // Mute Gate -> [wet: insertInputAdapter, dry: insertDryAdapter].
            // ON/OFF del PAD = crossfade fra i due rami (vedi AudioChannelStrip).
            engine.connect(
                insertStageSource,
                to: [
                    AVAudioConnectionPoint(node: channel.insertInputAdapter, bus: 0),
                    AVAudioConnectionPoint(node: channel.insertDryAdapter, bus: 0)
                ],
                fromBus: 0,
                format: stereoFormat
            )
            engine.connect(
                channel.insertInputAdapter,
                to: insertNode,
                format: inFmt
            )
            engine.connect(
                insertNode,
                to: channel.insertOutputAdapter,
                format: outFmt
            )
            engine.connect(
                channel.insertOutputAdapter,
                to: channel.faderMixerNode,
                fromBus: 0,
                toBus: 0,
                format: stereoFormat
            )
            engine.connect(
                channel.insertDryAdapter,
                to: channel.faderMixerNode,
                fromBus: 0,
                toBus: 1,
                format: stereoFormat
            )
            channel.applyInsertBypassState()
        } else {
            engine.connect(
                insertStageSource,
                to: channel.faderMixerNode,
                format: stereoFormat
            )
        }
    }

    /// Ricollega a motore acceso solo gli stadi Pre-Insert / PAD di CH1-6 i cui
    /// plugin sono appena cambiati. AUX, master e gli altri canali non vengono
    /// toccati, quindi le code di delay e riverbero continuano. Ogni modifica
    /// sta a monte di un mixer (Mute Gate o Fader Mixer), come richiede
    /// AVAudioEngine per i cambi a motore acceso. Va chiamato a player fermi.
    private func rewireRunningChannel(
        _ channel: AudioChannelStrip,
        preInsertChanged: Bool,
        insertChanged: Bool
    ) {
        func disconnectOutputs(_ nodes: [AVAudioNode]) {
            for node in nodes where node.engine === engine {
                engine.disconnectNodeOutput(node)
            }
        }

        func attachIfNeeded(_ nodes: [AVAudioNode]) {
            for node in nodes where node.engine !== engine {
                engine.attach(node)
            }
        }

        if preInsertChanged {
            disconnectOutputs([
                channel.eqNode,
                channel.preInsertInputAdapter,
                channel.preInsertOutputAdapter
            ])
            if let node = channel.preInsertFXNode {
                attachIfNeeded([channel.preInsertInputAdapter, node, channel.preInsertOutputAdapter])
            }
            connectPreInsertStage(channel)
            channel.preInsertInputAdapter.outputVolume = 1.0
            channel.preInsertOutputAdapter.outputVolume = 1.0
            channel.applyPreInsertBypassState()
        }

        if insertChanged {
            disconnectOutputs([
                channel.muteGateMixer,
                channel.insertInputAdapter,
                channel.insertOutputAdapter,
                channel.insertDryAdapter
            ])
            if let node = channel.insertFXNode {
                attachIfNeeded([
                    channel.insertInputAdapter,
                    node,
                    channel.insertOutputAdapter,
                    channel.insertDryAdapter
                ])
            }
            connectInsertStage(channel)
            channel.insertInputAdapter.outputVolume = 1.0
            channel.applyInsertBypassState()
            channel.applyPan()
        }
    }

    private func validatedPluginFormat(_ candidate: AVAudioFormat) -> AVAudioFormat {
        if candidate.sampleRate > 0 &&
            candidate.channelCount >= 1 &&
            candidate.channelCount <= 2 {
            return candidate
        }

        return stereoFormat
    }

    private func rebuildFullAudioGraph() {
        isReconfiguringAudioGraph = true
        defer { isReconfiguringAudioGraph = false }

        // 1. Ferma l'engine e rimuove i tap di metering prima della riconfigurazione.
        if engine.isRunning {
            engine.stop()
        }

        isEngineRunning = false

        removeMasterMeterTap()
        for channel in channels {
            channel.removeMeterTap()
            channel.invalidateScheduleToken()
            channel.player.stop()
        }

        // 2. Attacca i nodi FX, Master Post-FX e gli adattatori di formato.
        var fxNodes: [AVAudioNode] = [
            masterPostFXMixer,
            masterPluginInputAdapter,
            masterPluginOutputAdapter,

            aux1FXMixer,
            aux1FXNode,
            aux1PluginInputAdapter,
            aux1PluginOutputAdapter,

            aux2FXMixer,
            aux2FXNode,
            aux2PluginInputAdapter,
            aux2PluginOutputAdapter
        ]

        if let masterNode = masterFXNode {
            fxNodes.append(masterNode)
        }

        if let customPlugin = aux1CustomFXNode {
            fxNodes.append(customPlugin)
        }

        if let customPlugin = aux2CustomFXNode {
            fxNodes.append(customPlugin)
        }

        for node in fxNodes where node.engine !== engine {
            engine.attach(node)
        }

        // Gli adattatori e il post-mixer non devono alterare il livello.
        masterPostFXMixer.outputVolume = 1.0
        masterPluginInputAdapter.outputVolume = 1.0
        masterPluginOutputAdapter.outputVolume = 1.0
        aux1PluginInputAdapter.outputVolume = 1.0
        aux1PluginOutputAdapter.outputVolume = 1.0
        aux2PluginInputAdapter.outputVolume = 1.0
        aux2PluginOutputAdapter.outputVolume = 1.0

        // 3. Attacca i nodi dei canali.
        for channel in channels {
            var nodes: [AVAudioNode] = [
                channel.player,
                channel.eqNode,
                channel.muteGateMixer,
                channel.faderMixerNode,
                channel.filterNode,
                channel.aux1SendNode,
                channel.aux2SendNode
            ]

            if let preInsertNode = channel.preInsertFXNode {
                nodes.append(channel.preInsertInputAdapter)
                nodes.append(preInsertNode)
                nodes.append(channel.preInsertOutputAdapter)
            }

            if let insertNode = channel.insertFXNode {
                nodes.append(channel.insertInputAdapter)
                nodes.append(insertNode)
                nodes.append(channel.insertOutputAdapter)
                nodes.append(channel.insertDryAdapter)
            }

            if channel.hasAuxFXInStrip {
                nodes.append(channel.returnGainNode)
            }

            for node in nodes where node.engine !== engine {
                engine.attach(node)
            }
        }

        // 4. Disconnette le uscite precedenti (incluso mainMixerNode per Master Post-FX).
        engine.disconnectNodeOutput(engine.mainMixerNode)

        for channel in channels {
            engine.disconnectNodeOutput(channel.player)
            if channel.returnGainNode.engine === engine {
                engine.disconnectNodeOutput(channel.returnGainNode)
            }
            engine.disconnectNodeOutput(channel.eqNode)
            if channel.preInsertInputAdapter.engine === engine {
                engine.disconnectNodeOutput(channel.preInsertInputAdapter)
            }
            if let preInsertNode = channel.preInsertFXNode, preInsertNode.engine === engine {
                engine.disconnectNodeOutput(preInsertNode)
            }
            if channel.preInsertOutputAdapter.engine === engine {
                engine.disconnectNodeOutput(channel.preInsertOutputAdapter)
            }
            engine.disconnectNodeOutput(channel.muteGateMixer)
            if channel.insertInputAdapter.engine === engine {
                engine.disconnectNodeOutput(channel.insertInputAdapter)
            }
            if let insertNode = channel.insertFXNode, insertNode.engine === engine {
                engine.disconnectNodeOutput(insertNode)
            }
            if channel.insertOutputAdapter.engine === engine {
                engine.disconnectNodeOutput(channel.insertOutputAdapter)
            }
            if channel.insertDryAdapter.engine === engine {
                engine.disconnectNodeOutput(channel.insertDryAdapter)
            }
            engine.disconnectNodeOutput(channel.faderMixerNode)
            engine.disconnectNodeOutput(channel.filterNode)
            engine.disconnectNodeOutput(channel.aux1SendNode)
            engine.disconnectNodeOutput(channel.aux2SendNode)
        }

        for node in fxNodes {
            if node is AVAudioSinkNode {
                engine.disconnectNodeInput(node)
            } else {
                engine.disconnectNodeOutput(node)
            }
        }

        // 5. MASTER OUTPUT: MainMixerNode -> (Master FX ->) masterPostFXMixer -> OutputNode.
        if let masterNode = masterFXNode {
            let masterInFmt = masterFXInputFormat
                ?? validatedPluginFormat(masterNode.inputFormat(forBus: 0))
            let masterOutFmt = masterFXOutputFormat
                ?? validatedPluginFormat(masterNode.outputFormat(forBus: 0))

            engine.connect(
                engine.mainMixerNode,
                to: masterPluginInputAdapter,
                format: stereoFormat
            )
            engine.connect(
                masterPluginInputAdapter,
                to: masterNode,
                format: masterInFmt
            )
            engine.connect(
                masterNode,
                to: masterPluginOutputAdapter,
                format: masterOutFmt
            )
            engine.connect(
                masterPluginOutputAdapter,
                to: masterPostFXMixer,
                format: stereoFormat
            )
        } else {
            engine.connect(
                engine.mainMixerNode,
                to: masterPostFXMixer,
                format: stereoFormat
            )
        }

        engine.connect(
            masterPostFXMixer,
            to: engine.outputNode,
            format: nil
        )

        // 6. AUX1 (dentro la strip CH7):
        // Send -> Gain -> Mute -> Filtro -> input adapter -> plugin -> output adapter -> EQ CH7.
        let activeAux1FXNode: AVAudioNode =
            aux1CustomFXNode ?? aux1FXNode

        let aux1PluginInputFormat: AVAudioFormat
        let aux1PluginOutputFormat: AVAudioFormat

        if aux1CustomFXNode != nil,
           let customIn = aux1CustomInputFormat,
           let customOut = aux1CustomOutputFormat {
            aux1PluginInputFormat = customIn
            aux1PluginOutputFormat = customOut
        } else {
            aux1PluginInputFormat = validatedPluginFormat(
                activeAux1FXNode.inputFormat(forBus: 0)
            )
            aux1PluginOutputFormat = validatedPluginFormat(
                activeAux1FXNode.outputFormat(forBus: 0)
            )
        }

        print(
            "[AUX1] Plugin input: " +
            "\(aux1PluginInputFormat.channelCount) ch, " +
            "\(aux1PluginInputFormat.sampleRate) Hz"
        )

        print(
            "[AUX1] Plugin output: " +
            "\(aux1PluginOutputFormat.channelCount) ch, " +
            "\(aux1PluginOutputFormat.sampleRate) Hz"
        )

        // Somma send AUX1 -> CH7 Gain (-> Mute -> Filtro, in connectChannelGraph)
        // -> Filtro CH7 -> FX AUX1 -> EQ CH7.
        engine.connect(
            aux1FXMixer,
            to: channels[6].returnGainNode,
            format: stereoFormat
        )

        engine.connect(
            channels[6].filterNode,
            to: aux1PluginInputAdapter,
            format: stereoFormat
        )

        engine.connect(
            aux1PluginInputAdapter,
            to: activeAux1FXNode,
            format: aux1PluginInputFormat
        )

        engine.connect(
            activeAux1FXNode,
            to: aux1PluginOutputAdapter,
            format: aux1PluginOutputFormat
        )

        engine.connect(
            aux1PluginOutputAdapter,
            to: channels[6].eqNode,
            format: stereoFormat
        )

        // 7. AUX2 (routing classico, prima della strip CH8):
        // Send stereo -> input adapter -> plugin -> output adapter -> CH8.
        let activeAux2FXNode: AVAudioNode =
            aux2CustomFXNode ?? aux2FXNode

        let aux2PluginInputFormat: AVAudioFormat
        let aux2PluginOutputFormat: AVAudioFormat

        if aux2CustomFXNode != nil,
           let customIn = aux2CustomInputFormat,
           let customOut = aux2CustomOutputFormat {
            aux2PluginInputFormat = customIn
            aux2PluginOutputFormat = customOut
        } else {
            aux2PluginInputFormat = validatedPluginFormat(
                activeAux2FXNode.inputFormat(forBus: 0)
            )
            aux2PluginOutputFormat = validatedPluginFormat(
                activeAux2FXNode.outputFormat(forBus: 0)
            )
        }

        print(
            "[AUX2] Plugin input: " +
            "\(aux2PluginInputFormat.channelCount) ch, " +
            "\(aux2PluginInputFormat.sampleRate) Hz"
        )

        print(
            "[AUX2] Plugin output: " +
            "\(aux2PluginOutputFormat.channelCount) ch, " +
            "\(aux2PluginOutputFormat.sampleRate) Hz"
        )

        engine.connect(
            aux2FXMixer,
            to: aux2PluginInputAdapter,
            format: stereoFormat
        )

        engine.connect(
            aux2PluginInputAdapter,
            to: activeAux2FXNode,
            format: aux2PluginInputFormat
        )

        engine.connect(
            activeAux2FXNode,
            to: aux2PluginOutputAdapter,
            format: aux2PluginOutputFormat
        )

        engine.connect(
            aux2PluginOutputAdapter,
            to: channels[7].eqNode,
            format: stereoFormat
        )

        // 8. Ricostruzione degli 8 canali e tap dB meter (canali + master post-FX stereo).
        for channel in channels {
            connectChannelGraph(channel)
            channel.setMeterTapPoint(effectiveMeterTapPoint)
            channel.installMeterTap()
        }
        installMasterMeterTap()

        // 9. Prepara l'engine.
        engine.prepare()

        print(
            "[AUDIO GRAPH] Routing Insert per canale + AUX1 + AUX2 + Master Post-FX ricostruito."
        )
    }

    // MARK: - AUX Effect Selection

    private enum PluginFormatValidation {
        case valid(input: AVAudioFormat, output: AVAudioFormat)
        case invalid(String)
    }

    private func negotiatePluginFormats(
        for plugin: AVAudioUnit,
        engineSampleRate: Double
    ) -> PluginFormatValidation {
        let au = plugin.auAudioUnit

        guard au.inputBusses.count > 0,
              au.outputBusses.count > 0 else {
            return .invalid("Plugin senza bus audio I/O compatibili.")
        }

        if let caps = au.channelCapabilities, caps.count >= 2 {
            var supportsStereoOrMono = false
            var idx = 0

            while idx + 1 < caps.count {
                let inCap = caps[idx].intValue
                let outCap = caps[idx + 1].intValue
                let inOK = (inCap < 0 || inCap == 1 || inCap == 2)
                let outOK = (outCap < 0 || outCap == 1 || outCap == 2)

                if inOK && outOK {
                    supportsStereoOrMono = true
                    break
                }
                idx += 2
            }

            if !supportsStereoOrMono {
                return .invalid("Plugin surround non compatibile: scegli la versione Stereo (2->2).")
            }
        }

        var candidates: [(AVAudioFormat, AVAudioFormat)] = [
            (stereoFormat, stereoFormat)
        ]

        if engineSampleRate > 0 && engineSampleRate != 44100.0,
           let stereoEngine = AVAudioFormat(
            standardFormatWithSampleRate: engineSampleRate,
            channels: 2
           ) {
            candidates.append((stereoEngine, stereoEngine))
        }

        if let mono441 = AVAudioFormat(
            standardFormatWithSampleRate: 44100.0,
            channels: 1
        ) {
            candidates.append((mono441, stereoFormat))

            if engineSampleRate > 0 && engineSampleRate != 44100.0,
               let monoEngine = AVAudioFormat(
                standardFormatWithSampleRate: engineSampleRate,
                channels: 1
               ),
               let stereoEngine = AVAudioFormat(
                standardFormatWithSampleRate: engineSampleRate,
                channels: 2
               ) {
                candidates.append((monoEngine, stereoEngine))
            }

            candidates.append((mono441, mono441))
        }

        var lastErrorDescription = "Formato audio non supportato."

        for (inFmt, outFmt) in candidates {
            do {
                try au.inputBusses[0].setFormat(inFmt)
                try au.outputBusses[0].setFormat(outFmt)
                try au.allocateRenderResources()
                if au.renderResourcesAllocated {
                    au.deallocateRenderResources()
                }
                return .valid(input: inFmt, output: outFmt)
            } catch {
                if au.renderResourcesAllocated {
                    au.deallocateRenderResources()
                }
                lastErrorDescription = error.localizedDescription
            }
        }

        return .invalid("Plugin non compatibile stereo: \(lastErrorDescription)")
    }

    func setAux1Plugin(_ component: AVAudioUnitComponent) {
        let requestID = UUID()
        aux1PluginLoadRequestID = requestID
        aux1PluginError = nil
        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate

        print("[AUX1] Caricamento plugin: \(component.name)")

        AVAudioUnit.instantiate(
            with: component.audioComponentDescription,
            options: []
        ) { [weak self] audioUnit, error in
            let validation = audioUnit.flatMap {
                self?.negotiatePluginFormats(for: $0, engineSampleRate: engineSampleRate)
            }

            DispatchQueue.main.async {
                guard let self = self,
                      self.aux1PluginLoadRequestID == requestID else {
                    return
                }

                if let error = error {
                    self.aux1PluginError = error.localizedDescription
                    print("[AUX1 ERROR] \(error.localizedDescription)")
                    return
                }

                guard let audioUnit = audioUnit,
                      let validation = validation else {
                    self.aux1PluginError =
                        "Impossibile istanziare il plugin."
                    return
                }

                switch validation {
                case .valid(let inFmt, let outFmt):
                    self.installAux1Plugin(
                        audioUnit,
                        name: component.name,
                        inputFormat: inFmt,
                        outputFormat: outFmt
                    )

                case .invalid(let reason):
                    self.aux1PluginError = reason
                    print("[AUX1 UNSUPPORTED] \(component.name): \(reason)")
                }
            }
        }
    }

    private func performAudioGraphUpdate(
        resumeIfPlaying: Bool,
        mutation: () -> Void
    ) {
        let totalStart = HostTimeClock.nowTicks()
        PerfLogger.shared.pushContext("performAudioGraphUpdate")
        defer { PerfLogger.shared.popContext() }

        let pauseHostTime = mach_absolute_time()

        if resumeIfPlaying {
            for channel in channels {
                channel.pauseForGraphRebuild(atHostTime: pauseHostTime)
            }
        }
        let pauseMs = HostTimeClock.milliseconds(from: totalStart)

        isReconfiguringAudioGraph = true
        let stopStart = HostTimeClock.nowTicks()
        engine.stop()
        let stopMs = HostTimeClock.milliseconds(from: stopStart)

        let rebuildStart = HostTimeClock.nowTicks()
        mutation()
        rebuildFullAudioGraph()
        let rebuildMs = HostTimeClock.milliseconds(from: rebuildStart)

        isReconfiguringAudioGraph = false

        let startStart = HostTimeClock.nowTicks()
        var resumeMs = 0.0
        if resumeIfPlaying {
            startEngine()
            let resumeStart = HostTimeClock.nowTicks()

            let channelsToResume = channels.filter {
                $0.prepareResumeAfterGraphRebuild()
            }

            let startHostTime = mach_absolute_time()
                + AVAudioTime.hostTime(forSeconds: 0.12)

            for channel in channelsToResume {
                channel.resumeAfterGraphRebuild(atHostTime: startHostTime)
            }

            isPlaying = !channelsToResume.isEmpty
            resumeMs = HostTimeClock.milliseconds(from: resumeStart)
        } else {
            startEngine()
            isPlaying = false
        }
        let startAndResumeMs = HostTimeClock.milliseconds(from: startStart)
        let totalMs = HostTimeClock.milliseconds(from: totalStart)

        if totalMs >= 150.0 {
            PerfLogger.shared.log(String(
                format: "[PERF GRAPH] rebuild playing=%@ pause=%.1fms stop=%.1fms graph=%.1fms start=%.1fms resume=%.1fms TOTAL=%.1fms",
                resumeIfPlaying ? "YES" : "NO",
                pauseMs,
                stopMs,
                rebuildMs,
                startAndResumeMs - resumeMs,
                resumeMs,
                totalMs
            ))
        }
    }

    private func installAux1Plugin(
        _ plugin: AVAudioUnit,
        name: String,
        inputFormat: AVAudioFormat,
        outputFormat: AVAudioFormat
    ) {
        pluginWindowManager.closeWindow(for: .aux1)
        let resumePlayback = isPlaying

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            if let oldPlugin = aux1CustomFXNode {
                engine.disconnectNodeInput(oldPlugin)
                engine.disconnectNodeOutput(oldPlugin)

                if oldPlugin.engine === engine {
                    engine.detach(oldPlugin)
                }
            }

            aux1CustomFXNode = plugin
            aux1CustomInputFormat = inputFormat
            aux1CustomOutputFormat = outputFormat
            aux1PluginName = name
            aux1PluginError = nil
            if let defaultDesc = Self.defaultAux1Config.componentDescription,
               descriptorMatches(plugin, defaultDesc) {
                applyFullState(Self.defaultAux1Config.fullStateData, to: plugin)
            }
        }

        print("[AUX1] Plugin installato: \(name)")
    }

    func openAux1GUI(forceGeneric: Bool = false) {
        let activeUnit: AVAudioUnit = aux1CustomFXNode ?? aux1FXNode
        let title = "AUX 1 — \(aux1PluginName ?? aux1EffectType.defaultDisplayName)"

        pluginWindowManager.openGUI(
            for: activeUnit,
            slot: .aux1,
            title: title,
            forceGeneric: forceGeneric
        ) { [weak self] in
            guard let self = self else { return false }
            return (self.aux1CustomFXNode ?? self.aux1FXNode) === activeUnit
        }
    }

    func clearAux1Plugin() {
        guard aux1CustomFXNode != nil || aux1PluginName != nil else { return }
        setAux1EffectType(aux1EffectType)
    }

    func setAux2Plugin(_ component: AVAudioUnitComponent) {
        let requestID = UUID()
        aux2PluginLoadRequestID = requestID
        aux2PluginError = nil
        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate

        print("[AUX2] Caricamento plugin: \(component.name)")

        AVAudioUnit.instantiate(
            with: component.audioComponentDescription,
            options: []
        ) { [weak self] audioUnit, error in
            let validation = audioUnit.flatMap {
                self?.negotiatePluginFormats(for: $0, engineSampleRate: engineSampleRate)
            }

            DispatchQueue.main.async {
                guard let self = self,
                      self.aux2PluginLoadRequestID == requestID else {
                    return
                }

                if let error = error {
                    self.aux2PluginError = error.localizedDescription
                    print("[AUX2 ERROR] \(error.localizedDescription)")
                    return
                }

                guard let audioUnit = audioUnit,
                      let validation = validation else {
                    self.aux2PluginError =
                        "Impossibile istanziare il plugin."
                    return
                }

                switch validation {
                case .valid(let inFmt, let outFmt):
                    self.installAux2Plugin(
                        audioUnit,
                        name: component.name,
                        inputFormat: inFmt,
                        outputFormat: outFmt
                    )

                case .invalid(let reason):
                    self.aux2PluginError = reason
                    print("[AUX2 UNSUPPORTED] \(component.name): \(reason)")
                }
            }
        }
    }

    private func installAux2Plugin(
        _ plugin: AVAudioUnit,
        name: String,
        inputFormat: AVAudioFormat,
        outputFormat: AVAudioFormat
    ) {
        pluginWindowManager.closeWindow(for: .aux2)
        let resumePlayback = isPlaying

        let isDefaultAux2Plugin = Self.defaultAux2Config.componentDescription.map {
            descriptorMatches(plugin, $0)
        } ?? false

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            if let oldPlugin = aux2CustomFXNode {
                engine.disconnectNodeInput(oldPlugin)
                engine.disconnectNodeOutput(oldPlugin)

                if oldPlugin.engine === engine {
                    engine.detach(oldPlugin)
                }
            }

            aux2CustomFXNode = plugin
            aux2CustomInputFormat = inputFormat
            aux2CustomOutputFormat = outputFormat
            aux2PluginName = name
            aux2PluginError = nil
            if isDefaultAux2Plugin {
                applyFullState(Self.defaultAux2Config.fullStateData, to: plugin)
                applyJ37CustomDefaults(to: plugin)
            }
        }

        refreshAux2ParameterBindings()
        if isDefaultAux2Plugin {
            applyDefaultDelayTempoToAux2()
        }
        print("[AUX2] Plugin installato: \(name)")
    }

    func openAux2GUI(forceGeneric: Bool = false) {
        let activeUnit: AVAudioUnit = aux2CustomFXNode ?? aux2FXNode
        let title = "AUX 2 — \(aux2PluginName ?? aux2EffectType.defaultDisplayName)"

        pluginWindowManager.openGUI(
            for: activeUnit,
            slot: .aux2,
            title: title,
            forceGeneric: forceGeneric
        ) { [weak self] in
            guard let self = self else { return false }
            return (self.aux2CustomFXNode ?? self.aux2FXNode) === activeUnit
        }
    }

    func clearAux2Plugin() {
        guard aux2CustomFXNode != nil || aux2PluginName != nil else { return }
        setAux2EffectType(aux2EffectType)
    }

    // MARK: - Per-Channel Insert FX (CH1..CH8)

    func setChannelInsertPlugin(at index: Int, component: AVAudioUnitComponent) {
        guard index >= 0 && index < channels.count else { return }
        let channel = channels[index]
        let requestID = UUID()
        channel.insertLoadRequestID = requestID
        channel.insertPluginError = nil
        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate

        print("[CH\(index + 1) INSERT] Caricamento plugin: \(component.name)")

        AVAudioUnit.instantiate(
            with: component.audioComponentDescription,
            options: []
        ) { [weak self, weak channel] audioUnit, error in
            let validation = audioUnit.flatMap {
                self?.negotiatePluginFormats(for: $0, engineSampleRate: engineSampleRate)
            }

            DispatchQueue.main.async {
                guard let self = self,
                      let channel = channel,
                      channel.insertLoadRequestID == requestID else {
                    return
                }

                if let error = error {
                    channel.insertPluginError = error.localizedDescription
                    print("[CH\(index + 1) INSERT ERROR] \(error.localizedDescription)")
                    return
                }

                guard let audioUnit = audioUnit,
                      let validation = validation else {
                    channel.insertPluginError = "Impossibile istanziare il plugin."
                    return
                }

                switch validation {
                case .valid(let inFmt, let outFmt):
                    self.installChannelInsertPlugin(
                        at: index,
                        plugin: audioUnit,
                        name: component.name,
                        inputFormat: inFmt,
                        outputFormat: outFmt
                    )

                case .invalid(let reason):
                    channel.insertPluginError = reason
                    print("[CH\(index + 1) INSERT UNSUPPORTED] \(component.name): \(reason)")
                }
            }
        }
    }

    func setChannelInsertBuiltIn(at index: Int, type: AuxEffectType) {
        guard index >= 0 && index < channels.count else { return }
        let channel = channels[index]
        channel.insertLoadRequestID = UUID()

        let builtInNode = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
        let inFmt = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
        let outFmt = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))

        installChannelInsertPlugin(
            at: index,
            plugin: builtInNode,
            name: type.defaultDisplayName,
            inputFormat: inFmt,
            outputFormat: outFmt
        )
    }

    private func detachAndClearNode(_ node: AVAudioUnit?) {
        guard let node = node else { return }
        if node === masterMeterTapNode {
            // Il tap dei LED master sta su questo plugin: va tolto prima del detach.
            removeMasterMeterTap()
        }
        if node.engine === engine {
            engine.disconnectNodeInput(node)
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
    }

    private func installChannelInsertPlugin(
        at index: Int,
        plugin: AVAudioUnit,
        name: String,
        inputFormat: AVAudioFormat,
        outputFormat: AVAudioFormat
    ) {
        guard index >= 0 && index < channels.count else { return }
        let channel = channels[index]
        pluginWindowManager.closeWindow(for: .channelInsert(index))
        let resumePlayback = isPlaying

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            detachAndClearNode(channel.insertFXNode)
            channel.insertFXNode = plugin
            channel.insertInputFormat = inputFormat
            channel.insertOutputFormat = outputFormat
            channel.insertPluginName = name
            channel.insertPluginError = nil
            if let defaultDesc = Self.defaultPadConfig.componentDescription,
               descriptorMatches(plugin, defaultDesc) {
                applyFullState(Self.defaultPadConfig.fullStateData, to: plugin)
                applyMetaFlangerCustomDefaults(to: plugin)
            }
            channel.applyInsertBypassState()
        }

        print("[CH\(index + 1) INSERT] Plugin installato: \(name)")
    }

    func clearChannelInsert(at index: Int) {
        guard index >= 0 && index < channels.count else { return }
        let channel = channels[index]
        channel.insertLoadRequestID = UUID()
        pluginWindowManager.closeWindow(for: .channelInsert(index))

        // In Prepare "Nessun effetto" sul PAD viene scritto subito nel
        // metadata.json del pack caricato (anche se lo slot era già vuoto),
        // così non torna il PAD salvato in precedenza.
        if operatingMode == .prepare {
            persistClearedChannelInsertToLoadedPack(at: index)
        }

        guard channel.insertFXNode != nil || channel.insertPluginName != nil || channel.insertPluginError != nil else {
            return
        }

        let resumePlayback = isPlaying
        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            detachAndClearNode(channel.insertFXNode)
            channel.insertFXNode = nil
            channel.insertInputFormat = nil
            channel.insertOutputFormat = nil
            channel.insertPluginName = nil
            channel.insertPluginError = nil
        }

        print("[CH\(index + 1) INSERT] Insert rimosso (bypass diretto).")
    }

    private func persistClearedChannelInsertToLoadedPack(at index: Int) {
        guard let folderURL = loadedPackURL else { return }
        let metaURL = folderURL.appendingPathComponent("metadata.json")
        let packIndex = availablePacks.firstIndex { $0.folderURL == folderURL }

        var metadata: StemPackMetadata
        if let data = try? Data(contentsOf: metaURL),
           let decoded = try? JSONDecoder().decode(StemPackMetadata.self, from: data) {
            metadata = decoded
        } else if let idx = packIndex {
            metadata = availablePacks[idx].metadata
        } else {
            return
        }

        let slotCount = max(8, channels.count)
        var inserts: [FXSlotConfiguration?]
        if let existing = metadata.channelInsertFX {
            inserts = existing
        } else if let legacyPad = metadata.padFX {
            // Schema vecchio: un PAD unico per CH1-6 -> esplicita per canale.
            inserts = (0..<slotCount).map { $0 < 6 ? legacyPad : nil }
        } else {
            inserts = []
        }
        if inserts.count < slotCount {
            inserts.append(contentsOf: [FXSlotConfiguration?](repeating: nil, count: slotCount - inserts.count))
        }
        inserts[index] = nil
        metadata.padFX = nil
        metadata.channelInsertFX = inserts

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(metadata)
            try data.write(to: metaURL, options: .atomic)
            if let idx = packIndex {
                availablePacks[idx].metadata = metadata
            }
            print("[CH\(index + 1) INSERT] 'Nessun effetto' salvato in \(metaURL.path)")
        } catch {
            print("[CH\(index + 1) INSERT WARN] Impossibile salvare 'Nessun effetto': \(error.localizedDescription)")
        }
    }

    func clearAllChannelInserts() {
        var needsUpdate = false
        for i in 0..<channels.count {
            let channel = channels[i]
            channel.insertLoadRequestID = UUID()
            pluginWindowManager.closeWindow(for: .channelInsert(i))
            if channel.insertFXNode != nil ||
                channel.insertPluginName != nil ||
                channel.insertPluginError != nil ||
                channel.isInsertActive {
                needsUpdate = true
            }
        }

        guard needsUpdate else { return }

        let resumePlayback = isPlaying
        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            for channel in channels {
                detachAndClearNode(channel.insertFXNode)
                channel.insertFXNode = nil
                channel.insertInputFormat = nil
                channel.insertOutputFormat = nil
                channel.insertPluginName = nil
                channel.insertPluginError = nil
                channel.isInsertActive = false
            }
        }

        print("[INSERT PAD] Rimossi tutti i plugin dagli Insert dei canali.")
    }

    func setAllInsertPadBuiltIn(type: AuxEffectType) {
        let totalChannels = channels.count
        guard totalChannels > 0 else { return }

        var builtInNodes: [(node: AVAudioUnitEffect, inFmt: AVAudioFormat, outFmt: AVAudioFormat)] = []
        builtInNodes.reserveCapacity(totalChannels)

        for i in 0..<totalChannels {
            channels[i].insertLoadRequestID = UUID()
            channels[i].insertPluginError = nil
            pluginWindowManager.closeWindow(for: .channelInsert(i))

            let node = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
            let inFmt = validatedPluginFormat(node.inputFormat(forBus: 0))
            let outFmt = validatedPluginFormat(node.outputFormat(forBus: 0))
            builtInNodes.append((node, inFmt, outFmt))
        }

        let resumePlayback = isPlaying
        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            for i in 0..<totalChannels {
                let channel = channels[i]
                let item = builtInNodes[i]
                detachAndClearNode(channel.insertFXNode)
                channel.insertFXNode = item.node
                channel.insertInputFormat = item.inFmt
                channel.insertOutputFormat = item.outFmt
                channel.insertPluginName = type.defaultDisplayName
                channel.insertPluginError = nil
                channel.applyInsertBypassState()
            }
        }

        let configs: [FXSlotConfiguration?] = (0..<totalChannels).map { i in
            captureOptionalFXSlotConfiguration(
                node: channels[i].insertFXNode,
                pluginName: channels[i].insertPluginName,
                fallbackBuiltInType: type
            )
        }
        persistSetAllInsertPadFXMetadata(configs: configs, pluginLabel: type.defaultDisplayName)
        print("[INSERT PAD] Set All Insert Pad FX (built-in): \(type.defaultDisplayName)")
    }

    func setAllInsertPadPlugin(_ component: AVAudioUnitComponent) {
        let totalChannels = channels.count
        guard totalChannels > 0 else { return }

        let reqIDs = (0..<totalChannels).map { _ in UUID() }
        for i in 0..<totalChannels {
            channels[i].insertLoadRequestID = reqIDs[i]
            channels[i].insertPluginError = nil
        }

        insertCleanupIsError = false
        insertCleanupStatusMessage = "Caricamento '\(component.name)' su tutti i canali..."

        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let group = DispatchGroup()
        let lock = NSLock()
        var results = [InstantiatedPluginCandidate?](repeating: nil, count: totalChannels)

        for i in 0..<totalChannels {
            group.enter()
            AVAudioUnit.instantiate(
                with: component.audioComponentDescription,
                options: []
            ) { [weak self] audioUnit, error in
                var candidate: InstantiatedPluginCandidate
                if let error = error {
                    candidate = InstantiatedPluginCandidate(
                        audioUnit: nil,
                        pluginName: component.name,
                        inputFormat: nil,
                        outputFormat: nil,
                        errorMessage: error.localizedDescription
                    )
                } else if let audioUnit = audioUnit, let self = self {
                    switch self.negotiatePluginFormats(for: audioUnit, engineSampleRate: engineSampleRate) {
                    case .valid(let inFmt, let outFmt):
                        candidate = InstantiatedPluginCandidate(
                            audioUnit: audioUnit,
                            pluginName: component.name,
                            inputFormat: inFmt,
                            outputFormat: outFmt,
                            errorMessage: nil
                        )
                    case .invalid(let reason):
                        candidate = InstantiatedPluginCandidate(
                            audioUnit: nil,
                            pluginName: component.name,
                            inputFormat: nil,
                            outputFormat: nil,
                            errorMessage: reason
                        )
                    }
                } else {
                    candidate = InstantiatedPluginCandidate(
                        audioUnit: nil,
                        pluginName: component.name,
                        inputFormat: nil,
                        outputFormat: nil,
                        errorMessage: "Impossibile istanziare '\(component.name)'."
                    )
                }

                lock.lock()
                results[i] = candidate
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }

            for i in 0..<totalChannels {
                guard self.channels[i].insertLoadRequestID == reqIDs[i] else {
                    return
                }
            }

            if let firstFailure = results.compactMap({ $0?.errorMessage }).first {
                self.insertCleanupIsError = true
                self.insertCleanupStatusMessage = "Errore Set All Insert Pad FX ('\(component.name)'): \(firstFailure)"
                print("[INSERT PAD ERROR] Set All fallito per '\(component.name)': \(firstFailure)")
                return
            }

            var resolved: [(unit: AVAudioUnit, inFmt: AVAudioFormat, outFmt: AVAudioFormat)] = []
            resolved.reserveCapacity(totalChannels)
            for i in 0..<totalChannels {
                guard let candidate = results[i],
                      let unit = candidate.audioUnit,
                      let inFmt = candidate.inputFormat,
                      let outFmt = candidate.outputFormat else {
                    self.insertCleanupIsError = true
                    self.insertCleanupStatusMessage = "Errore Set All Insert Pad FX: istanza mancante su CH \(i + 1)."
                    return
                }
                resolved.append((unit, inFmt, outFmt))
            }

            for i in 0..<totalChannels {
                self.pluginWindowManager.closeWindow(for: .channelInsert(i))
            }

            let resumePlayback = self.isPlaying
            self.performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
                for i in 0..<totalChannels {
                    let channel = self.channels[i]
                    let item = resolved[i]
                    self.detachAndClearNode(channel.insertFXNode)
                    channel.insertFXNode = item.unit
                    channel.insertInputFormat = item.inFmt
                    channel.insertOutputFormat = item.outFmt
                    channel.insertPluginName = component.name
                    channel.insertPluginError = nil
                    if let defaultDesc = Self.defaultPadConfig.componentDescription,
                       self.descriptorMatches(item.unit, defaultDesc) {
                        self.applyFullState(Self.defaultPadConfig.fullStateData, to: item.unit)
                        self.applyMetaFlangerCustomDefaults(to: item.unit)
                    }
                    channel.applyInsertBypassState()
                }
            }

            let configs: [FXSlotConfiguration?] = (0..<totalChannels).map { i in
                self.captureOptionalFXSlotConfiguration(
                    node: self.channels[i].insertFXNode,
                    pluginName: self.channels[i].insertPluginName
                )
            }
            self.persistSetAllInsertPadFXMetadata(configs: configs, pluginLabel: component.name)
            print("[INSERT PAD] Set All Insert Pad FX: '\(component.name)' su \(totalChannels) canali.")
        }
    }

    func openChannelInsertGUI(at index: Int, forceGeneric: Bool = false) {
        guard index >= 0 && index < channels.count else { return }
        let channel = channels[index]
        guard let activeUnit = channel.insertFXNode else { return }
        let title = "CH \(index + 1) INSERT — \(channel.insertPluginName ?? "Plugin")"

        pluginWindowManager.openGUI(
            for: activeUnit,
            slot: .channelInsert(index),
            title: title,
            forceGeneric: forceGeneric
        ) { [weak channel] in
            guard let channel = channel else { return false }
            return channel.insertFXNode === activeUnit
        }
    }

    // MARK: - Per-Channel Top Pre-Insert FX (Pre-Freeze Dynamics / Compressor, CH1..CH6)

    func setChannelPreInsertPlugin(at index: Int, component: AVAudioUnitComponent) {
        guard operatingMode == .prepare else { return }
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        let requestID = UUID()
        channel.preInsertLoadRequestID = requestID
        channel.preInsertPluginError = nil
        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate

        print("[CH\(index + 1) PRE-INSERT] Caricamento plugin: \(component.name)")

        AVAudioUnit.instantiate(
            with: component.audioComponentDescription,
            options: []
        ) { [weak self, weak channel] audioUnit, error in
            let validation = audioUnit.flatMap {
                self?.negotiatePluginFormats(for: $0, engineSampleRate: engineSampleRate)
            }

            DispatchQueue.main.async {
                guard let self = self,
                      let channel = channel,
                      channel.preInsertLoadRequestID == requestID,
                      self.operatingMode == .prepare else {
                    return
                }

                if let error = error {
                    channel.preInsertPluginError = error.localizedDescription
                    print("[CH\(index + 1) PRE-INSERT ERROR] \(error.localizedDescription)")
                    return
                }

                guard let audioUnit = audioUnit,
                      let validation = validation else {
                    channel.preInsertPluginError = "Impossibile istanziare il plugin."
                    return
                }

                switch validation {
                case .valid(let inFmt, let outFmt):
                    self.installChannelPreInsertPlugin(
                        at: index,
                        plugin: audioUnit,
                        name: component.name,
                        inputFormat: inFmt,
                        outputFormat: outFmt
                    )

                case .invalid(let reason):
                    channel.preInsertPluginError = reason
                    print("[CH\(index + 1) PRE-INSERT UNSUPPORTED] \(component.name): \(reason)")
                }
            }
        }
    }

    func setChannelPreInsertBuiltIn(at index: Int, type: AuxEffectType) {
        guard operatingMode == .prepare else { return }
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        channel.preInsertLoadRequestID = UUID()

        let builtInNode = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
        let inFmt = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
        let outFmt = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))

        installChannelPreInsertPlugin(
            at: index,
            plugin: builtInNode,
            name: type.defaultDisplayName,
            inputFormat: inFmt,
            outputFormat: outFmt
        )
    }

    private func installChannelPreInsertPlugin(
        at index: Int,
        plugin: AVAudioUnit,
        name: String,
        inputFormat: AVAudioFormat,
        outputFormat: AVAudioFormat
    ) {
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        pluginWindowManager.closeWindow(for: .channelPreInsert(index))
        let resumePlayback = isPlaying

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            detachAndClearNode(channel.preInsertFXNode)
            channel.preInsertFXNode = plugin
            channel.preInsertInputFormat = inputFormat
            channel.preInsertOutputFormat = outputFormat
            channel.preInsertPluginName = name
            channel.preInsertPluginError = nil
            channel.isPreInsertActive = true
            channel.applyPreInsertBypassState()
        }

        hasUnfrozenPrepareChanges = true
        print("[CH\(index + 1) PRE-INSERT] Plugin installato: \(name)")
    }

    func clearChannelPreInsert(at index: Int) {
        guard operatingMode == .prepare else { return }
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        channel.preInsertLoadRequestID = UUID()
        pluginWindowManager.closeWindow(for: .channelPreInsert(index))

        guard channel.preInsertFXNode != nil || channel.preInsertPluginName != nil || channel.preInsertPluginError != nil else {
            return
        }

        let resumePlayback = isPlaying
        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            detachAndClearNode(channel.preInsertFXNode)
            channel.preInsertFXNode = nil
            channel.preInsertInputFormat = nil
            channel.preInsertOutputFormat = nil
            channel.preInsertPluginName = nil
            channel.preInsertPluginError = nil
        }

        hasUnfrozenPrepareChanges = true
        print("[CH\(index + 1) PRE-INSERT] Pre-Insert rimosso (bypass diretto).")
    }

    func openChannelPreInsertGUI(at index: Int, forceGeneric: Bool = false) {
        guard operatingMode == .prepare else { return }
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        guard let activeUnit = channel.preInsertFXNode else { return }
        let title = "CH \(index + 1) PRE-INSERT — \(channel.preInsertPluginName ?? "Plugin")"

        pluginWindowManager.openGUI(
            for: activeUnit,
            slot: .channelPreInsert(index),
            title: title,
            forceGeneric: forceGeneric
        ) { [weak channel] in
            guard let channel = channel else { return false }
            return channel.preInsertFXNode === activeUnit
        }
    }

    func toggleChannelPreInsertActive(at index: Int) {
        guard operatingMode == .prepare else { return }
        guard index >= 0 && index < min(6, channels.count) else { return }
        channels[index].isPreInsertActive.toggle()
    }

    func toggleChannelEQEnabled(at index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].isEQEnabled.toggle()
    }

    // MARK: - MASTER FX (Post-MainMixer Output)

    func setMasterPlugin(_ component: AVAudioUnitComponent) {
        let requestID = UUID()
        masterPluginLoadRequestID = requestID
        masterPluginError = nil
        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate

        print("[MASTER FX] Caricamento plugin: \(component.name)")

        AVAudioUnit.instantiate(
            with: component.audioComponentDescription,
            options: []
        ) { [weak self] audioUnit, error in
            let validation = audioUnit.flatMap {
                self?.negotiatePluginFormats(for: $0, engineSampleRate: engineSampleRate)
            }

            DispatchQueue.main.async {
                guard let self = self,
                      self.masterPluginLoadRequestID == requestID else {
                    return
                }

                if let error = error {
                    self.masterPluginError = error.localizedDescription
                    print("[MASTER FX ERROR] \(error.localizedDescription)")
                    return
                }

                guard let audioUnit = audioUnit,
                      let validation = validation else {
                    self.masterPluginError = "Impossibile istanziare il plugin."
                    return
                }

                switch validation {
                case .valid(let inFmt, let outFmt):
                    self.installMasterPlugin(
                        audioUnit,
                        name: component.name,
                        inputFormat: inFmt,
                        outputFormat: outFmt
                    )

                case .invalid(let reason):
                    self.masterPluginError = reason
                    print("[MASTER FX UNSUPPORTED] \(component.name): \(reason)")
                }
            }
        }
    }

    func setMasterBuiltInEffect(_ type: AuxEffectType) {
        masterPluginLoadRequestID = UUID()
        let builtInNode = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
        let inFmt = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
        let outFmt = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))

        installMasterPlugin(
            builtInNode,
            name: type.defaultDisplayName,
            inputFormat: inFmt,
            outputFormat: outFmt
        )
    }

    private func installMasterPlugin(
        _ plugin: AVAudioUnit,
        name: String,
        inputFormat: AVAudioFormat,
        outputFormat: AVAudioFormat
    ) {
        pluginWindowManager.closeWindow(for: .master)
        let resumePlayback = isPlaying

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            detachAndClearNode(masterFXNode)
            masterFXNode = plugin
            masterFXInputFormat = inputFormat
            masterFXOutputFormat = outputFormat
            masterPluginName = name
            masterPluginError = nil
            if let defaultDesc = Self.defaultMasterConfig.componentDescription,
               descriptorMatches(plugin, defaultDesc) {
                applyFullState(Self.defaultMasterConfig.fullStateData, to: plugin)
                applyL1UltramaximizerCustomDefaults(to: plugin)
            }
        }

        print("[MASTER FX] Plugin installato: \(name)")
        isMasterStartupResolved = true // scelta esplicita dell'utente
        persistMasterFX()
    }

    func clearMasterPlugin() {
        masterPluginLoadRequestID = UUID()
        pluginWindowManager.closeWindow(for: .master)

        guard masterFXNode != nil || masterPluginName != nil || masterPluginError != nil else {
            return
        }

        let resumePlayback = isPlaying
        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            detachAndClearNode(masterFXNode)
            masterFXNode = nil
            masterFXInputFormat = nil
            masterFXOutputFormat = nil
            masterPluginName = nil
            masterPluginError = nil
        }

        print("[MASTER FX] Master FX rimosso (bypass diretto).")
        isMasterStartupResolved = true // scelta esplicita dell'utente
        persistMasterFX()
    }

    // MARK: - Master FX persistente (impostazione dell'app, non dei pack)

    private var isMasterStartupResolved = false

    private struct PersistedMasterFX: Codable {
        /// nil = nessun Master FX (bypass) scelto esplicitamente.
        var config: FXSlotConfiguration?
    }

    private static var persistedMasterFXURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base
            .appendingPathComponent("LiveStemPlayer", isDirectory: true)
            .appendingPathComponent("master_fx.json")
    }

    private static func loadPersistedMasterFX() -> PersistedMasterFX? {
        guard let url = persistedMasterFXURL,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(PersistedMasterFX.self, from: data)
        } catch {
            print("[MASTER FX WARN] master_fx.json non leggibile, uso il default: \(error.localizedDescription)")
            return nil
        }
    }

    /// Salva Master FX corrente (plugin + stato + parametri). Chiamato quando
    /// cambia il plugin, al "Salva" e alla chiusura dell'app, così anche le
    /// modifiche fatte nella GUI del plugin vengono ricordate.
    func persistMasterFX() {
        // Finché il Master di avvio non è stato caricato, o se il plugin non
        // si è potuto caricare, non sovrascrivere il file con "nessun FX".
        guard isMasterStartupResolved,
              !(masterFXNode == nil && masterPluginError != nil),
              let url = Self.persistedMasterFXURL else { return }
        let payload = PersistedMasterFX(
            config: captureOptionalFXSlotConfiguration(
                node: masterFXNode,
                pluginName: masterPluginName
            )
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(payload).write(to: url, options: .atomic)
        } catch {
            print("[MASTER FX WARN] Impossibile salvare master_fx.json: \(error.localizedDescription)")
        }
    }

    func openMasterGUI(forceGeneric: Bool = false) {
        guard let activeUnit = masterFXNode else { return }
        let title = "MASTER FX — \(masterPluginName ?? "Plugin")"

        pluginWindowManager.openGUI(
            for: activeUnit,
            slot: .master,
            title: title,
            forceGeneric: forceGeneric
        ) { [weak self] in
            guard let self = self else { return false }
            return self.masterFXNode === activeUnit
        }
    }

    func setAux1EffectType(_ type: AuxEffectType) {
        guard type != aux1EffectType ||
            aux1CustomFXNode != nil ||
            aux1PluginName != nil else {
            return
        }

        pluginWindowManager.closeWindow(for: .aux1)
        aux1PluginLoadRequestID = UUID()
        let resumePlayback = isPlaying

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            if let customPlugin = aux1CustomFXNode {
                engine.disconnectNodeInput(customPlugin)
                engine.disconnectNodeOutput(customPlugin)

                if customPlugin.engine === engine {
                    engine.detach(customPlugin)
                }
            }

            aux1CustomFXNode = nil
            aux1CustomInputFormat = nil
            aux1CustomOutputFormat = nil
            aux1PluginName = nil
            aux1PluginError = nil

            aux1EffectType = type
            aux1FXNode = makeAuxEffectNode(for: type, aux: 1)
        }
    }

    func setAux2EffectType(_ type: AuxEffectType) {
        guard type != aux2EffectType ||
            aux2CustomFXNode != nil ||
            aux2PluginName != nil else {
            return
        }

        pluginWindowManager.closeWindow(for: .aux2)
        aux2PluginLoadRequestID = UUID()
        let resumePlayback = isPlaying

        performAudioGraphUpdate(resumeIfPlaying: resumePlayback) {
            if let customPlugin = aux2CustomFXNode {
                engine.disconnectNodeInput(customPlugin)
                engine.disconnectNodeOutput(customPlugin)

                if customPlugin.engine === engine {
                    engine.detach(customPlugin)
                }
            }

            aux2CustomFXNode = nil
            aux2CustomInputFormat = nil
            aux2CustomOutputFormat = nil
            aux2PluginName = nil
            aux2PluginError = nil

            aux2EffectType = type
            aux2FXNode = makeAuxEffectNode(for: type, aux: 2)
        }

        refreshAux2ParameterBindings()
    }

    // MARK: - AUX Effect Parameters

    private func applyAux1Parameters() {
        guard !isApplyingLoadedAuxParameters else { return }
        configureAuxEffectNode(
            aux1FXNode,
            type: aux1EffectType,
            aux: 1
        )
    }

    private func applyAux2Parameters() {
        guard !isApplyingLoadedAuxParameters else { return }
        configureAuxEffectNode(
            aux2FXNode,
            type: aux2EffectType,
            aux: 2
        )
    }

    private func configureAuxEffectNode(
        _ node: AVAudioUnitEffect,
        type: AuxEffectType,
        aux: Int
    ) {
        switch type {
        case .reverb:
            guard let reverb = node as? AVAudioUnitReverb else {
                return
            }

            if aux == 0 {
                reverb.wetDryMix = 100.0
            } else {
                reverb.wetDryMix = aux == 1
                    ? aux1ReverbWetDry
                    : aux2ReverbWetDry
            }

        case .delay:
            guard let delay = node as? AVAudioUnitDelay else {
                return
            }

            if aux == 0 {
                delay.delayTime = 0.254
                delay.feedback = 60.0
                delay.lowPassCutoff = 15000.0
                delay.wetDryMix = 100.0
            } else if aux == 1 {
                delay.delayTime = aux1DelayTime
                delay.feedback = aux1DelayFeedback
                delay.lowPassCutoff = aux1DelayLowPass
                delay.wetDryMix = aux1DelayWetDry
            } else {
                delay.delayTime = aux2DelayTime
                delay.feedback = aux2DelayFeedback
                delay.lowPassCutoff = aux2DelayLowPass
                delay.wetDryMix = aux2DelayWetDry
            }

        case .distortion:
            guard let distortion = node as? AVAudioUnitDistortion else {
                return
            }

            if aux == 0 {
                distortion.preGain = 0.0
                distortion.wetDryMix = 100.0
            } else if aux == 1 {
                distortion.preGain = aux1DistortionPreGain
                distortion.wetDryMix = aux1DistortionWetDry
            } else {
                distortion.preGain = aux2DistortionPreGain
                distortion.wetDryMix = aux2DistortionWetDry
            }
        }
    }

    private func makeAuxEffectNode(
        for type: AuxEffectType,
        aux: Int,
        reverbPreset: AVAudioUnitReverbPreset = .mediumHall
    ) -> AVAudioUnitEffect {
        let node: AVAudioUnitEffect

        switch type {
        case .reverb:
            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(reverbPreset)
            node = reverb

        case .delay:
            node = AVAudioUnitDelay()

        case .distortion:
            let distortion = AVAudioUnitDistortion()
            distortion.loadFactoryPreset(.drumsBitBrush)
            node = distortion
        }

        configureAuxEffectNode(node, type: type, aux: aux)
        return node
    }

    // MARK: - Audio Engine

    private func setupAudioEngineRouting() {
        rebuildFullAudioGraph()
    }

    private func hasValidOutputFormat() -> Bool {
        let outFormat = engine.outputNode.outputFormat(forBus: 0)
        let mixFormat = engine.mainMixerNode.outputFormat(forBus: 0)

        return outFormat.sampleRate > 0 &&
            outFormat.channelCount > 0 &&
            mixFormat.sampleRate > 0 &&
            mixFormat.channelCount > 0
    }

    func startEngine() {
        if engine.isRunning && hasValidOutputFormat() {
            isEngineRunning = true
            return
        }

        guard hasValidOutputFormat() else {
            isEngineRunning = false
            return
        }

        do {
            engine.prepare()
            try engine.start()
            isEngineRunning = engine.isRunning
        } catch {
            isEngineRunning = false
            print("[AUDIO ENGINE ERROR] Impossibile avviare l'engine: \(error)")
        }
    }

    private func isChannelLocalGraphValid(
        _ channel: AudioChannelStrip
    ) -> Bool {
        var nodes: [AVAudioNode] = [
            channel.player,
            channel.eqNode,
            channel.muteGateMixer,
            channel.faderMixerNode,
            channel.filterNode,
            channel.aux1SendNode,
            channel.aux2SendNode
        ]

        if let preNode = channel.preInsertFXNode {
            nodes.append(channel.preInsertInputAdapter)
            nodes.append(preNode)
            nodes.append(channel.preInsertOutputAdapter)
        }

        if let insertNode = channel.insertFXNode {
            nodes.append(channel.insertInputAdapter)
            nodes.append(insertNode)
            nodes.append(channel.insertOutputAdapter)
            nodes.append(channel.insertDryAdapter)
        }

        let isReturn = channel.hasAuxFXInStrip
        if isReturn {
            nodes.append(channel.returnGainNode)
        }

        guard nodes.allSatisfy({ $0.engine === engine }) else {
            return false
        }

        if isReturn {
            // CH7: Gain -> Mute -> Filtro (Filtro -> FX AUX -> EQ e' in isSharedAudioGraphValid).
            guard engine.outputConnectionPoints(for: channel.returnGainNode, outputBus: 0)
                    .contains(where: { $0.node === channel.muteGateMixer }),
                  engine.outputConnectionPoints(for: channel.muteGateMixer, outputBus: 0)
                    .contains(where: { $0.node === channel.filterNode }) else {
                return false
            }
        }

        if channel.index < 6 {
            let playerOutputs = engine.outputConnectionPoints(
                for: channel.player,
                outputBus: 0
            )
            guard playerOutputs.contains(where: { $0.node === channel.eqNode }) else {
                return false
            }
        }

        let eqOutputs = engine.outputConnectionPoints(
            for: channel.eqNode,
            outputBus: 0
        )

        // CH1-6 e CH8: EQ -> (Pre-Insert ->) Mute Gate -> stadio PAD/Volume.
        // CH7: EQ -> (Pre-Insert ->) stadio PAD/Volume.
        let insertStageSource: AVAudioNode
        if let preNode = channel.preInsertFXNode {
            // EQ -> preIn -> plugin -> preOut
            guard eqOutputs.contains(where: { $0.node === channel.preInsertInputAdapter }),
                engine.outputConnectionPoints(for: channel.preInsertInputAdapter, outputBus: 0)
                    .contains(where: { $0.node === preNode }),
                engine.outputConnectionPoints(for: preNode, outputBus: 0)
                    .contains(where: { $0.node === channel.preInsertOutputAdapter }) else {
                return false
            }
            if isReturn {
                insertStageSource = channel.preInsertOutputAdapter
            } else {
                guard engine.outputConnectionPoints(for: channel.preInsertOutputAdapter, outputBus: 0)
                    .contains(where: { $0.node === channel.muteGateMixer }) else {
                    return false
                }
                insertStageSource = channel.muteGateMixer
            }
        } else if isReturn {
            insertStageSource = channel.eqNode
        } else {
            guard eqOutputs.contains(where: { $0.node === channel.muteGateMixer }) else {
                return false
            }
            insertStageSource = channel.muteGateMixer
        }

        let muteOutputs = engine.outputConnectionPoints(
            for: insertStageSource,
            outputBus: 0
        )

        if let insertNode = channel.insertFXNode {
            guard muteOutputs.contains(where: { $0.node === channel.insertInputAdapter }),
                  engine.outputConnectionPoints(for: channel.insertInputAdapter, outputBus: 0).contains(where: { $0.node === insertNode }),
                  engine.outputConnectionPoints(for: insertNode, outputBus: 0).contains(where: { $0.node === channel.insertOutputAdapter }),
                  engine.outputConnectionPoints(for: channel.insertOutputAdapter, outputBus: 0).contains(where: { $0.node === channel.faderMixerNode }),
                  muteOutputs.contains(where: { $0.node === channel.insertDryAdapter }),
                  engine.outputConnectionPoints(for: channel.insertDryAdapter, outputBus: 0).contains(where: { $0.node === channel.faderMixerNode }) else {
                return false
            }
        } else {
            guard muteOutputs.contains(where: {
                $0.node === channel.faderMixerNode
            }) else {
                return false
            }
        }

        if !isReturn {
            guard engine.outputConnectionPoints(for: channel.faderMixerNode, outputBus: 0)
                .contains(where: { $0.node === channel.filterNode }) else {
                return false
            }
        }

        // Le uscite verso Main/AUX partono dal filtro live (dopo il fader) sui
        // CH1-6 e CH8, dal fader su CH7 (il suo filtro sta prima dell'FX1).
        let faderOutputs = engine.outputConnectionPoints(
            for: isReturn ? channel.faderMixerNode : channel.filterNode,
            outputBus: 0
        )

        guard faderOutputs.contains(where: {
            $0.node === engine.mainMixerNode
        }) else {
            return false
        }

        if channel.index < 6 {
            guard faderOutputs.contains(where: {
                $0.node === channel.aux1SendNode
            }),
            faderOutputs.contains(where: {
                $0.node === channel.aux2SendNode
            }) else {
                return false
            }

            let aux1Outputs = engine.outputConnectionPoints(
                for: channel.aux1SendNode,
                outputBus: 0
            )
            guard aux1Outputs.contains(where: {
                $0.node === aux1FXMixer
            }) else {
                return false
            }

            let aux2Outputs = engine.outputConnectionPoints(
                for: channel.aux2SendNode,
                outputBus: 0
            )
            guard aux2Outputs.contains(where: {
                $0.node === aux2FXMixer
            }) else {
                return false
            }

        } else if channel.index == 6 {
            guard faderOutputs.contains(where: {
                $0.node === channel.aux2SendNode
            }) else {
                return false
            }

            let sendOutputs = engine.outputConnectionPoints(
                for: channel.aux2SendNode,
                outputBus: 0
            )
            guard sendOutputs.contains(where: {
                $0.node === aux2FXMixer
            }) else {
                return false
            }
        }

        return true
    }

    private func isSharedAudioGraphValid() -> Bool {
        // Verifica routing AUX1.
        let activeAux1FXNode: AVAudioNode = aux1CustomFXNode ?? aux1FXNode
        guard engine.outputConnectionPoints(for: aux1FXMixer, outputBus: 0).contains(where: { $0.node === channels[6].returnGainNode }),
              engine.outputConnectionPoints(for: channels[6].filterNode, outputBus: 0).contains(where: { $0.node === aux1PluginInputAdapter }),
              engine.outputConnectionPoints(for: aux1PluginInputAdapter, outputBus: 0).contains(where: { $0.node === activeAux1FXNode }),
              engine.outputConnectionPoints(for: activeAux1FXNode, outputBus: 0).contains(where: { $0.node === aux1PluginOutputAdapter }),
              engine.outputConnectionPoints(for: aux1PluginOutputAdapter, outputBus: 0).contains(where: { $0.node === channels[6].eqNode }) else {
            return false
        }

        // Verifica routing AUX2.
        let activeAux2FXNode: AVAudioNode = aux2CustomFXNode ?? aux2FXNode
        guard engine.outputConnectionPoints(for: aux2FXMixer, outputBus: 0).contains(where: { $0.node === aux2PluginInputAdapter }),
              engine.outputConnectionPoints(for: aux2PluginInputAdapter, outputBus: 0).contains(where: { $0.node === activeAux2FXNode }),
              engine.outputConnectionPoints(for: activeAux2FXNode, outputBus: 0).contains(where: { $0.node === aux2PluginOutputAdapter }),
              engine.outputConnectionPoints(for: aux2PluginOutputAdapter, outputBus: 0).contains(where: { $0.node === channels[7].eqNode }) else {
            return false
        }

        // Verifica routing MASTER Post-FX.
        let mainMixerOutputs = engine.outputConnectionPoints(
            for: engine.mainMixerNode,
            outputBus: 0
        )

        if let masterNode = masterFXNode {
            guard masterNode.engine === engine,
                  mainMixerOutputs.contains(where: { $0.node === masterPluginInputAdapter }),
                  engine.outputConnectionPoints(for: masterPluginInputAdapter, outputBus: 0).contains(where: { $0.node === masterNode }),
                  engine.outputConnectionPoints(for: masterNode, outputBus: 0).contains(where: { $0.node === masterPluginOutputAdapter }),
                  engine.outputConnectionPoints(for: masterPluginOutputAdapter, outputBus: 0).contains(where: { $0.node === masterPostFXMixer }) else {
                return false
            }
        } else {
            guard mainMixerOutputs.contains(where: {
                $0.node === masterPostFXMixer
            }) else {
                return false
            }
        }

        let masterPostOutputs = engine.outputConnectionPoints(
            for: masterPostFXMixer,
            outputBus: 0
        )

        return masterPostOutputs.contains(where: {
            $0.node === engine.outputNode
        })
    }

    private func isChannelGraphValid(
        _ channel: AudioChannelStrip
    ) -> Bool {
        return isChannelLocalGraphValid(channel) && isSharedAudioGraphValid()
    }

    private func ensureChannelsReadyForPlayback(
        _ candidateChannels: [AudioChannelStrip]
    ) -> [AudioChannelStrip] {
        let withFiles = candidateChannels.filter { $0.currentFile != nil }
        guard !withFiles.isEmpty else { return [] }

        var needsRebuild = !isSharedAudioGraphValid()
        if !needsRebuild {
            for channel in withFiles {
                if !isChannelLocalGraphValid(channel) {
                    needsRebuild = true
                    break
                }
            }
        }

        if needsRebuild {
            print("[AUDIO GRAPH] Routing non valido, ricostruzione...")
            rebuildFullAudioGraph()
            startEngine()
        }

        guard engine.isRunning,
              hasValidOutputFormat(),
              isSharedAudioGraphValid() else {
            return []
        }

        return withFiles.filter { isChannelLocalGraphValid($0) }
    }

    private func ensureChannelReady(
        _ channel: AudioChannelStrip
    ) -> Bool {
        guard channel.currentFile != nil else {
            return false
        }

        if !isChannelGraphValid(channel) {
            print("[AUDIO GRAPH] Routing non valido CH \(channel.index + 1).")
            rebuildFullAudioGraph()
            startEngine()
        }

        guard engine.isRunning,
              hasValidOutputFormat(),
              isChannelGraphValid(channel) else {
            print("[AUDIO ERROR] CH \(channel.index + 1) non pronto.")
            return false
        }

        return true
    }

    // MARK: - Gestione StemPacks

    private func resolveDefaultStemPacksDirectory() -> URL? {
        let fm = FileManager.default

        let cwdURL = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("StemPacks")

        if fm.fileExists(atPath: cwdURL.path) {
            return cwdURL
        }

        var searchURL = URL(
            fileURLWithPath: CommandLine.arguments[0]
        ).deletingLastPathComponent()

        for _ in 0..<5 {
            let candidate = searchURL.appendingPathComponent("StemPacks")

            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }

            searchURL.deleteLastPathComponent()
        }

        return nil
    }

    private func resolveStemPacksDirectoryInfo() -> (url: URL?, path: String, isCustom: Bool, error: String?) {
        let fm = FileManager.default

        if let savedCustom = UserDefaults.standard.string(forKey: Self.customStemPacksDirectoryDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !savedCustom.isEmpty {
            let expandedPath = NSString(string: savedCustom).expandingTildeInPath
            let standardizedURL = URL(fileURLWithPath: expandedPath, isDirectory: true).standardizedFileURL
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: standardizedURL.path, isDirectory: &isDir), isDir.boolValue {
                return (standardizedURL, standardizedURL.path, true, nil)
            }
            return (
                nil,
                standardizedURL.path,
                true,
                "Cartella StemPacks non trovata: \(standardizedURL.path)"
            )
        }

        if let defaultURL = resolveDefaultStemPacksDirectory() {
            return (defaultURL, defaultURL.path, false, nil)
        }

        return (nil, "", false, "Cartella 'StemPacks' predefinita non trovata.")
    }

    private func resolveStemPacksDirectory() -> URL? {
        return resolveStemPacksDirectoryInfo().url
    }

    func setCustomStemPacksDirectory(_ url: URL) {
        let fm = FileManager.default
        let standardizedURL = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: standardizedURL.path, isDirectory: &isDir), isDir.boolValue else {
            stemPacksDirectoryPath = standardizedURL.path
            isUsingCustomStemPacksDirectory = true
            stemPacksDirectoryError = "Il percorso selezionato non è una cartella valida."
            return
        }

        UserDefaults.standard.set(standardizedURL.path, forKey: Self.customStemPacksDirectoryDefaultsKey)
        scanStemPacks()
    }

    func resetStemPacksDirectoryToDefault() {
        UserDefaults.standard.removeObject(forKey: Self.customStemPacksDirectoryDefaultsKey)
        scanStemPacks()
    }

    /// Importa una cartella di file audio come nuovo stem pack: la copia
    /// (solo file audio e metadata.json di primo livello) dentro la cartella
    /// StemPacks attiva, poi riscansiona e seleziona il nuovo pack.
    /// Gli ogg vengono convertiti in WAV.
    func importFolderAsStemPack(from sourceURL: URL) {
        guard !isImportingPack else { return }

        let sourceFolder = sourceURL.standardizedFileURL

        guard let rootURL = resolveStemPacksDirectory()?.standardizedFileURL else {
            packSaveIsError = true
            packSaveMessage = "Import fallito: cartella StemPacks non trovata. Impostala nelle Impostazioni."
            return
        }

        if sourceFolder.path == rootURL.path ||
            sourceFolder.deletingLastPathComponent().path == rootURL.path {
            packSaveIsError = true
            packSaveMessage = "La cartella è già dentro StemPacks."
            return
        }

        let allowedExt: Set<String> = ["wav", "aif", "aiff", "mp3", "m4a", "flac"]
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(
            at: sourceFolder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let audioFiles = entries.filter {
            (allowedExt.contains($0.pathExtension.lowercased()) || OggConverter.isOgg($0)) &&
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }
        let metadataFile = entries.first { $0.lastPathComponent == "metadata.json" }

        guard !audioFiles.isEmpty else {
            packSaveIsError = true
            packSaveMessage = "Nessun file audio (wav/aif/mp3/m4a/flac/ogg/opus) in \(sourceFolder.lastPathComponent)."
            return
        }

        // Nome univoco: "Nome", "Nome 2", "Nome 3"...
        let baseName = sourceFolder.lastPathComponent
        var destURL = rootURL.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: destURL.path) {
            destURL = rootURL.appendingPathComponent("\(baseName) \(suffix)", isDirectory: true)
            suffix += 1
        }

        let filesToCopy = audioFiles + (metadataFile.map { [$0] } ?? [])
        let destNames = OggConverter.destinationNames(for: filesToCopy)
        let oggCount = filesToCopy.filter(OggConverter.isOgg).count
        let finalDestURL = destURL
        // Nascosta: la playlist non la vede finché l'import non e' completo.
        let workURL = rootURL.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)

        isImportingPack = true
        packSaveIsError = false
        packSaveMessage = "Import di \(filesToCopy.count) file in corso..."

        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var errorText: String? = nil
            do {
                try fm.createDirectory(at: workURL, withIntermediateDirectories: false, attributes: nil)
                var oggIndex = 0
                for (file, name) in zip(filesToCopy, destNames) {
                    let target = workURL.appendingPathComponent(name)
                    guard OggConverter.isOgg(file) else {
                        try fm.copyItem(at: file, to: target)
                        continue
                    }
                    oggIndex += 1
                    let text = "Conversione ogg in WAV: \(oggIndex) di \(oggCount)..."
                    DispatchQueue.main.async { self.packSaveMessage = text }
                    try OggConverter.convertToWAV(from: file, to: target)
                }
                try fm.moveItem(at: workURL, to: finalDestURL)
            } catch {
                errorText = error.localizedDescription
                try? fm.removeItem(at: workURL)
            }

            DispatchQueue.main.async {
                self.isImportingPack = false
                if let errorText = errorText {
                    self.packSaveIsError = true
                    self.packSaveMessage = "Import fallito: \(errorText)"
                    print("[STEMPACKS] Import fallito da \(sourceFolder.path): \(errorText)")
                    return
                }

                self.scanStemPacks()
                self.addPackToSetlist(named: finalDestURL.lastPathComponent)
                if let idx = self.setlistPacks.firstIndex(where: {
                    $0.folderName == finalDestURL.lastPathComponent
                }) {
                    self.highlightedPackIndex = idx
                }
                self.packSaveIsError = false
                self.packSaveMessage = "Importato \"\(finalDestURL.lastPathComponent)\" (\(audioFiles.count) file audio)."
                print("[STEMPACKS] Importato \(sourceFolder.path) -> \(finalDestURL.path)")
            }
        }
    }

    func scanAndLoadInitialStemPack() {
        scanStemPacks()
        highlightedPackIndex = 0
    }

    /// Riscansiona appena il pack in caricamento o in freeze ha finito.
    /// `newPack` e' uno stempack appena creato: va nella scaletta attiva.
    private func scanStemPacksWhenIdle(adding newPack: URL) {
        guard !isLoadingPack && !isFreezingPack else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.scanStemPacksWhenIdle(adding: newPack)
            }
            return
        }
        scanStemPacks()
        addPackToSetlist(named: newPack.lastPathComponent)
    }

    func scanStemPacks() {
        let dirInfo = resolveStemPacksDirectoryInfo()
        stemPacksDirectoryPath = dirInfo.path
        isUsingCustomStemPacksDirectory = dirInfo.isCustom
        stemPacksDirectoryError = dirInfo.error

        guard let rootURL = dirInfo.url else {
            print("[STEMPACKS] \(dirInfo.error ?? "Cartella 'StemPacks' non trovata.")")
            availablePacks = []
            setlistLibrary = nil
            highlightedPackIndex = 0
            return
        }

        let fm = FileManager.default

        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            stemPacksDirectoryError = "Impossibile leggere il contenuto di \(rootURL.path)"
            availablePacks = []
            setlistLibrary = nil
            highlightedPackIndex = 0
            return
        }

        let previousHighlightedURL: URL? = (setlistPacks.indices.contains(highlightedPackIndex))
            ? setlistPacks[highlightedPackIndex].folderURL
            : loadedPackURL

        let alphabeticalFolders = entries
            .filter {
                (try? $0.resourceValues(
                    forKeys: [.isDirectoryKey]
                ).isDirectory) == true
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare(
                    $1.lastPathComponent
                ) == .orderedAscending
            }

        availablePacks = alphabeticalFolders.map { folder in
            let metaURL = folder.appendingPathComponent("metadata.json")
            let hasFrozen = Self.packHasFrozenAudio(folderURL: folder)

            if let data = try? Data(contentsOf: metaURL),
               let decoded = try? JSONDecoder().decode(
                StemPackMetadata.self,
                from: data
               ) {
                return StemPackItem(
                    folderURL: folder,
                    metadata: decoded,
                    hasFrozenAudio: hasFrozen
                )
            }

            let fallbackMeta = StemPackMetadata(
                packName: folder.lastPathComponent,
                bpm: 120.0,
                channelSettings: []
            )

            return StemPackItem(
                folderURL: folder,
                metadata: fallbackMeta,
                hasFrozenAudio: hasFrozen
            )
        }

        syncSetlistLibrary(rootURL: rootURL)

        if let prevURL = previousHighlightedURL,
           let matchedIndex = setlistPacks.firstIndex(where: { $0.folderURL == prevURL }) {
            highlightedPackIndex = matchedIndex
        } else {
            highlightedPackIndex = 0
        }

        print("[STEMPACKS] Trovati \(availablePacks.count) pack in \(rootURL.path)")
        ensureDefaultPadFXLoaded()
    }

    @discardableResult
    private func writeInsertPadConfigurationAcrossPacks(
        in rootURL: URL,
        configs: [FXSlotConfiguration?],
        resetInsertActiveToFalse: Bool,
        createIfMissing: Bool
    ) -> Int {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        var modifiedCount = 0

        for folder in entries {
            let isDir = (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard isDir else { continue }

            let metaURL = folder.appendingPathComponent("metadata.json")
            var metadata: StemPackMetadata

            if fm.fileExists(atPath: metaURL.path) {
                guard let data = try? Data(contentsOf: metaURL),
                      let decoded = try? decoder.decode(StemPackMetadata.self, from: data) else {
                    continue
                }
                metadata = decoded
            } else if createIfMissing {
                metadata = StemPackMetadata(
                    packName: folder.lastPathComponent,
                    bpm: 120.0,
                    isBPMVerified: nil,
                    channelSettings: []
                )
            } else {
                continue
            }

            if resetInsertActiveToFalse {
                let hadLegacyPad = metadata.padFX != nil
                let hadChannelInserts = metadata.channelInsertFX?.contains(where: { $0 != nil }) ?? false
                let hadActiveInsertFlag = metadata.channelSettings.contains(where: { $0.isInsertActive == true })
                let needsExplicitEmptySchema = metadata.channelInsertFX == nil
                guard hadLegacyPad || hadChannelInserts || hadActiveInsertFlag || needsExplicitEmptySchema else {
                    continue
                }
            }

            metadata.padFX = nil
            metadata.channelInsertFX = configs
            if resetInsertActiveToFalse {
                for i in 0..<metadata.channelSettings.count {
                    if metadata.channelSettings[i].isInsertActive == true {
                        metadata.channelSettings[i].isInsertActive = false
                    }
                }
            }

            do {
                let updatedData = try encoder.encode(metadata)
                try updatedData.write(to: metaURL, options: .atomic)
                modifiedCount += 1
            } catch {
                print("[STEMPACKS INSERT PAD WARN] Errore scrittura \(metaURL.path): \(error.localizedDescription)")
            }
        }

        if modifiedCount > 0 {
            print("[STEMPACKS INSERT PAD] Aggiornati \(modifiedCount) metadata.json in \(rootURL.path)")
        }

        return modifiedCount
    }

    private func persistSetAllInsertPadFXMetadata(
        configs: [FXSlotConfiguration?],
        pluginLabel: String
    ) {
        var modifiedCount = 0
        if let rootURL = resolveStemPacksDirectory() {
            modifiedCount = writeInsertPadConfigurationAcrossPacks(
                in: rootURL,
                configs: configs,
                resetInsertActiveToFalse: false,
                createIfMissing: true
            )
            scanStemPacks()
        }

        insertCleanupIsError = false
        if modifiedCount > 0 {
            insertCleanupStatusMessage = "Set All Insert Pad FX: '\(pluginLabel)' applicato su tutti i canali e salvato in \(modifiedCount) pack."
        } else {
            insertCleanupStatusMessage = "Set All Insert Pad FX: '\(pluginLabel)' applicato su tutti i canali."
        }
        packSaveIsError = false
        packSaveMessage = insertCleanupStatusMessage
    }

    func resetAllInsertPadFX() {
        clearAllChannelInserts()

        let emptyInserts = [FXSlotConfiguration?](repeating: nil, count: max(8, channels.count))
        var modifiedCount = 0
        if let rootURL = resolveStemPacksDirectory() {
            modifiedCount = writeInsertPadConfigurationAcrossPacks(
                in: rootURL,
                configs: emptyInserts,
                resetInsertActiveToFalse: true,
                createIfMissing: false
            )
            scanStemPacks()
        }

        insertCleanupIsError = false
        if modifiedCount > 0 {
            insertCleanupStatusMessage = "Reset All Insert Pad FX completato (ripuliti \(modifiedCount) pack)."
        } else {
            insertCleanupStatusMessage = "Reset All Insert Pad FX completato su tutti i canali."
        }
        packSaveIsError = false
        packSaveMessage = insertCleanupStatusMessage
    }

    // MARK: - Scalette

    private static let setlistsFileName = "scalette.json"

    private func refreshSetlistPacks() {
        guard let names = setlistLibrary?.active.packs else {
            setlistPacks = []
            return
        }
        let packsByName = Dictionary(
            availablePacks.map { ($0.folderName, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        setlistPacks = names.compactMap { packsByName[$0] }
    }

    /// Legge le scalette dal disco e le allinea alle cartelle trovate.
    /// La prima volta la playlist di sempre diventa la prima scaletta.
    private func syncSetlistLibrary(rootURL: URL) {
        let fileURL = rootURL.appendingPathComponent(Self.setlistsFileName)
        let folderNames = availablePacks.map { $0.folderName }
        let saved = SetlistLibrary.load(from: fileURL)
        var library: SetlistLibrary

        if let saved = saved {
            library = saved
        } else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                // File illeggibile: si mette da parte, non si sovrascrive.
                let stamp = Int(Date().timeIntervalSince1970)
                let backupURL = rootURL.appendingPathComponent("scalette-illeggibile-\(stamp).json")
                try? FileManager.default.moveItem(at: fileURL, to: backupURL)
                print("[SCALETTE WARN] scalette.json illeggibile, spostato in \(backupURL.path)")
            }
            library = SetlistLibrary(
                packs: Self.legacySetlistOrder(rootURL: rootURL, folderNames: folderNames)
            )
        }

        library.sync(foldersOnDisk: folderNames)
        setlistLibrary = library
        if library != saved {
            persistSetlists()
        }
    }

    /// Ordine della vecchia playlist unica (`scaletta_order.json`), poi i
    /// pack mai ordinati in ordine alfabetico.
    private static func legacySetlistOrder(rootURL: URL, folderNames: [String]) -> [String] {
        let orderURL = rootURL.appendingPathComponent("scaletta_order.json")
        let savedOrder = (try? Data(contentsOf: orderURL))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        var result: [String] = []
        for name in savedOrder + folderNames
        where folderNames.contains(name) && !result.contains(name) {
            result.append(name)
        }
        return result
    }

    private func persistSetlists() {
        guard let library = setlistLibrary, let rootURL = resolveStemPacksDirectory() else { return }
        do {
            try library.save(to: rootURL.appendingPathComponent(Self.setlistsFileName))
        } catch {
            packSaveIsError = true
            packSaveMessage = "Scalette non salvate: \(error.localizedDescription)"
            print("[SCALETTE WARN] Impossibile salvare scalette.json: \(error.localizedDescription)")
        }
    }

    /// Modifica le scalette, le salva e tiene selezionato lo stesso brano.
    /// Il brano caricato continua a suonare anche se non e' piu' in scaletta.
    private func updateSetlists(_ change: (inout SetlistLibrary) -> Void) {
        guard var library = setlistLibrary else { return }
        let previousID = library.active.id
        let highlightedURL = setlistPacks.indices.contains(highlightedPackIndex)
            ? setlistPacks[highlightedPackIndex].folderURL
            : nil

        change(&library)
        guard library != setlistLibrary else { return }
        setlistLibrary = library

        // Cambiata scaletta: si riparte dal brano caricato, se c'e', o dal primo.
        let targetURL = library.active.id == previousID ? highlightedURL : loadedPackURL
        if let index = setlistPacks.firstIndex(where: { $0.folderURL == targetURL }) {
            highlightedPackIndex = index
        } else if library.active.id == previousID {
            highlightedPackIndex = max(0, min(highlightedPackIndex, setlistPacks.count - 1))
        } else {
            highlightedPackIndex = 0
        }

        persistSetlists()
        updateTransportLEDs()
    }

    func selectSetlist(id: String) {
        updateSetlists { $0.select(id: id) }
    }

    func createSetlist(named name: String) {
        updateSetlists { $0.create(name: name) }
    }

    func duplicateActiveSetlist(named name: String) {
        updateSetlists { $0.create(name: name, packs: $0.active.packs) }
    }

    func renameActiveSetlist(to name: String) {
        updateSetlists { $0.renameActive(to: name) }
    }

    func deleteActiveSetlist() {
        updateSetlists { $0.deleteActive() }
    }

    func addPackToSetlist(named folderName: String) {
        updateSetlists { $0.add(folderName) }
    }

    /// Toglie il brano solo dalla scaletta attiva: i file restano sul disco.
    func removePackFromSetlist(named folderName: String) {
        updateSetlists { $0.remove(folderName) }
    }

    func movePack(from sourceIndex: Int, to destinationIndex: Int) {
        guard setlistPacks.indices.contains(sourceIndex),
              setlistPacks.indices.contains(destinationIndex),
              sourceIndex != destinationIndex else {
            return
        }
        var names = setlistPacks.map { $0.folderName }
        names.insert(names.remove(at: sourceIndex), at: destinationIndex)
        updateSetlists { $0.reorder(visible: names) }
    }

    // MARK: - Prepare / Live-Set Mode & Offline Pre-Insert Freeze

    private static func frozenFolderURL(for packFolderURL: URL) -> URL {
        return packFolderURL.appendingPathComponent("_frozen", isDirectory: true)
    }

    private static func frozenFileURL(forOriginalURL origURL: URL, packFolderURL: URL) -> URL {
        return frozenFolderURL(for: packFolderURL)
            .appendingPathComponent(origURL.deletingPathExtension().lastPathComponent + ".wav")
    }

    private static func manifestFileURL(for packFolderURL: URL) -> URL {
        return frozenFolderURL(for: packFolderURL).appendingPathComponent("freeze_manifest.json")
    }

    private static func packHasFrozenAudio(folderURL: URL) -> Bool {
        let frozenDir = frozenFolderURL(for: folderURL)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: frozenDir.path, isDirectory: &isDir),
              isDir.boolValue,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: frozenDir,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return false
        }
        return files.contains { $0.pathExtension.lowercased() == "wav" }
    }

    private static func loadFrozenManifest(for packFolderURL: URL) -> FrozenPackManifest? {
        let url = manifestFileURL(for: packFolderURL)
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(FrozenPackManifest.self, from: data)
    }

    private static func writeFrozenManifest(_ manifest: FrozenPackManifest, to packFolderURL: URL) -> String? {
        let frozenDir = frozenFolderURL(for: packFolderURL)
        let manifestURL = manifestFileURL(for: packFolderURL)
        do {
            try FileManager.default.createDirectory(at: frozenDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(manifest)
            try data.write(to: manifestURL, options: .atomic)
            return nil
        } catch {
            return "Errore scrittura freeze_manifest.json: \(error.localizedDescription)"
        }
    }

    private static func cleanupEmptyFrozenFolderIfNeeded(for packFolderURL: URL) {
        let frozenDir = frozenFolderURL(for: packFolderURL)
        guard let remaining = try? FileManager.default.contentsOfDirectory(
            at: frozenDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ),
        remaining.isEmpty else {
            return
        }
        try? FileManager.default.removeItem(at: frozenDir)
    }

    private static func sourceFileFingerprint(for url: URL) -> (size: UInt64, mtime: TimeInterval) {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map { UInt64(max(0, $0)) } ?? 0
        let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0.0
        if size > 0 || mtime > 0.0 {
            return (size, mtime)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            let attrSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let attrDate = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0.0
            return (attrSize, attrDate)
        }
        return (0, 0.0)
    }

    private static func fxSlotConfigurationsMatch(_ a: FXSlotConfiguration?, _ b: FXSlotConfiguration?) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case (nil, _), (_, nil):
            return false
        case (let lhs?, let rhs?):
            if lhs.builtInEffectRawValue != rhs.builtInEffectRawValue { return false }
            if lhs.pluginName != rhs.pluginName { return false }
            if lhs.componentDescription != rhs.componentDescription { return false }
            if lhs.builtInParameters != rhs.builtInParameters { return false }

            switch (lhs.fullStateData, rhs.fullStateData) {
            case (nil, nil):
                return true
            case (nil, _), (_, nil):
                return false
            case (let dataA?, let dataB?):
                if dataA == dataB { return true }
                guard let plistA = try? PropertyListSerialization.propertyList(from: dataA, options: [], format: nil) as? NSDictionary,
                      let plistB = try? PropertyListSerialization.propertyList(from: dataB, options: [], format: nil) as? NSDictionary else {
                    return false
                }
                return plistA.isEqual(plistB)
            }
        }
    }

    private static func roundFreezeFloat(_ value: Double) -> Float {
        return Float((value * 100.0).rounded() / 100.0)
    }

    private static func makeFrozenEQSignature(from channel: AudioChannelStrip) -> FrozenEQSignature? {
        let eqOn = channel.isEQEnabled
        let lfActive = eqOn && abs(channel.lfGainDB) >= 0.01
        let lmfActive = eqOn && abs(channel.lmfGainDB) >= 0.01
        let hmfActive = eqOn && abs(channel.hmfGainDB) >= 0.01
        let hfActive = eqOn && abs(channel.hfGainDB) >= 0.01
        let anyBandActive = lfActive || lmfActive || hmfActive || hfActive
        // Il Gain del canale (pre Pre-Insert, come nel live) viene incluso nel freeze.
        let gain = max(-12.0, min(12.0, channel.gainValue))
        let gainActive = abs(gain) >= 0.01
        guard anyBandActive || gainActive else {
            return nil
        }

        return FrozenEQSignature(
            isEQEnabled: anyBandActive,
            lfGainDB: lfActive ? roundFreezeFloat(max(-15.0, min(15.0, channel.lfGainDB))) : 0.0,
            lfFreqHz: lfActive ? roundFreezeFloat(max(30.0, min(450.0, channel.lfFreqHz))) : 100.0,
            lfBell: lfActive ? channel.isLFBell : false,
            lmfGainDB: lmfActive ? roundFreezeFloat(max(-15.0, min(15.0, channel.lmfGainDB))) : 0.0,
            lmfFreqHz: lmfActive ? roundFreezeFloat(max(200.0, min(2500.0, channel.lmfFreqHz))) : 1000.0,
            lmfQ: lmfActive ? roundFreezeFloat(max(0.5, min(3.0, channel.lmfQ))) : 1.5,
            hmfGainDB: hmfActive ? roundFreezeFloat(max(-15.0, min(15.0, channel.hmfGainDB))) : 0.0,
            hmfFreqHz: hmfActive ? roundFreezeFloat(max(600.0, min(7000.0, channel.hmfFreqHz))) : 3000.0,
            hmfQ: hmfActive ? roundFreezeFloat(max(0.5, min(3.0, channel.hmfQ))) : 1.5,
            hfGainDB: hfActive ? roundFreezeFloat(max(-15.0, min(15.0, channel.hfGainDB))) : 0.0,
            hfFreqHz: hfActive ? roundFreezeFloat(max(1500.0, min(16000.0, channel.hfFreqHz))) : 8000.0,
            hfBell: hfActive ? channel.isHFBell : false,
            gainDB: gainActive ? roundFreezeFloat(gain) : nil
        )
    }

    private static func makeFrozenEQSignature(from settings: ChannelEQSettings) -> FrozenEQSignature? {
        let eqOn = settings.isEQEnabled ?? true

        let lfGain = Double(max(-15.0, min(15.0, settings.lowGainDB)))
        let lfFreq = Double(max(30.0, min(450.0, settings.lowFreqHz ?? 100.0)))
        let lfBell = settings.lfBell ?? false

        let lmfGain: Double
        let lmfFreq: Double
        let lmfQVal: Double
        if let savedLMFGain = settings.lmfGainDB {
            lmfGain = max(-15.0, min(15.0, Double(savedLMFGain)))
            lmfFreq = Double(max(200.0, min(2500.0, settings.lmfFreqHz ?? 1000.0)))
            lmfQVal = Double(max(0.5, min(3.0, settings.lmfQ ?? 1.5)))
        } else if abs(settings.midGainDB) >= 0.01 && Double(settings.midFreqHz ?? 1000.0) <= 1800.0 {
            lmfGain = max(-15.0, min(15.0, Double(settings.midGainDB)))
            lmfFreq = Double(max(200.0, min(2500.0, settings.midFreqHz ?? 1000.0)))
            lmfQVal = max(0.5, min(3.0, AudioChannelStrip.qFactor(fromBandwidth: Double(settings.midBandwidth ?? 1.0))))
        } else {
            lmfGain = 0.0
            lmfFreq = 1000.0
            lmfQVal = 1.5
        }

        let hmfGain: Double
        let hmfFreq: Double
        let hmfQVal: Double
        if let savedHMFGain = settings.hmfGainDB {
            hmfGain = max(-15.0, min(15.0, Double(savedHMFGain)))
            hmfFreq = Double(max(600.0, min(7000.0, settings.hmfFreqHz ?? 3000.0)))
            hmfQVal = Double(max(0.5, min(3.0, settings.hmfQ ?? 1.5)))
        } else if abs(settings.midGainDB) >= 0.01 && Double(settings.midFreqHz ?? 1000.0) > 1800.0 {
            hmfGain = max(-15.0, min(15.0, Double(settings.midGainDB)))
            hmfFreq = Double(max(600.0, min(7000.0, settings.midFreqHz ?? 3000.0)))
            hmfQVal = max(0.5, min(3.0, AudioChannelStrip.qFactor(fromBandwidth: Double(settings.midBandwidth ?? 1.0))))
        } else {
            hmfGain = 0.0
            hmfFreq = 3000.0
            hmfQVal = 1.5
        }

        let hfGain = Double(max(-15.0, min(15.0, settings.highGainDB)))
        let hfFreq = Double(max(1500.0, min(16000.0, settings.highFreqHz ?? 8000.0)))
        let hfBell = settings.hfBell ?? false

        let lfActive = eqOn && abs(lfGain) >= 0.01
        let lmfActive = eqOn && abs(lmfGain) >= 0.01
        let hmfActive = eqOn && abs(hmfGain) >= 0.01
        let hfActive = eqOn && abs(hfGain) >= 0.01
        let anyBandActive = lfActive || lmfActive || hmfActive || hfActive
        let gain = Double(max(-12.0, min(12.0, settings.gainDB)))
        let gainActive = abs(gain) >= 0.01
        guard anyBandActive || gainActive else {
            return nil
        }

        return FrozenEQSignature(
            isEQEnabled: anyBandActive,
            lfGainDB: lfActive ? roundFreezeFloat(lfGain) : 0.0,
            lfFreqHz: lfActive ? roundFreezeFloat(lfFreq) : 100.0,
            lfBell: lfActive ? lfBell : false,
            lmfGainDB: lmfActive ? roundFreezeFloat(lmfGain) : 0.0,
            lmfFreqHz: lmfActive ? roundFreezeFloat(lmfFreq) : 1000.0,
            lmfQ: lmfActive ? roundFreezeFloat(lmfQVal) : 1.5,
            hmfGainDB: hmfActive ? roundFreezeFloat(hmfGain) : 0.0,
            hmfFreqHz: hmfActive ? roundFreezeFloat(hmfFreq) : 3000.0,
            hmfQ: hmfActive ? roundFreezeFloat(hmfQVal) : 1.5,
            hfGainDB: hfActive ? roundFreezeFloat(hfGain) : 0.0,
            hfFreqHz: hfActive ? roundFreezeFloat(hfFreq) : 8000.0,
            hfBell: hfActive ? hfBell : false,
            gainDB: gainActive ? roundFreezeFloat(gain) : nil
        )
    }

    private static func frozenEQSignaturesMatch(_ a: FrozenEQSignature?, _ b: FrozenEQSignature?) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case (nil, _), (_, nil):
            return false
        case (let lhs?, let rhs?):
            return lhs.isEQEnabled == rhs.isEQEnabled &&
                abs(lhs.lfGainDB - rhs.lfGainDB) < 0.01 &&
                abs(lhs.lfFreqHz - rhs.lfFreqHz) < 0.5 &&
                lhs.lfBell == rhs.lfBell &&
                abs(lhs.lmfGainDB - rhs.lmfGainDB) < 0.01 &&
                abs(lhs.lmfFreqHz - rhs.lmfFreqHz) < 0.5 &&
                abs(lhs.lmfQ - rhs.lmfQ) < 0.01 &&
                abs(lhs.hmfGainDB - rhs.hmfGainDB) < 0.01 &&
                abs(lhs.hmfFreqHz - rhs.hmfFreqHz) < 0.5 &&
                abs(lhs.hmfQ - rhs.hmfQ) < 0.01 &&
                abs(lhs.hfGainDB - rhs.hfGainDB) < 0.01 &&
                abs(lhs.hfFreqHz - rhs.hfFreqHz) < 0.5 &&
                lhs.hfBell == rhs.hfBell &&
                abs((lhs.gainDB ?? 0.0) - (rhs.gainDB ?? 0.0)) < 0.01
        }
    }

    private static func frozenSignaturesMatch(_ a: FrozenChannelSignature, _ b: FrozenChannelSignature) -> Bool {
        guard a.channelIndex == b.channelIndex,
              a.stemFileName == b.stemFileName,
              a.sourceFileSize == b.sourceFileSize,
              abs(a.sourceModificationTimestamp - b.sourceModificationTimestamp) < 0.001,
              a.isPreInsertActive == b.isPreInsertActive else {
            return false
        }
        return fxSlotConfigurationsMatch(a.preInsertConfig, b.preInsertConfig) &&
            frozenEQSignaturesMatch(a.eqSnapshot, b.eqSnapshot)
    }

    private struct FreezePlan {
        let renderTasks: [ChannelFreezeTask]
        let targetSignatures: [FrozenChannelSignature]
        let desiredFrozenFileNames: Set<String>
        let staleFrozenURLs: [URL]
        let manifestChanged: Bool
    }

    private func computeFreezePlan(
        folderURL: URL,
        preInsertConfigs: [FXSlotConfiguration?]
    ) -> FreezePlan {
        let fm = FileManager.default
        let stemCount = min(6, channels.count)
        let existingManifest = Self.loadFrozenManifest(for: folderURL)
        let existingByChannel: [Int: FrozenChannelSignature] = Dictionary(
            uniqueKeysWithValues: (existingManifest?.channels ?? []).map { ($0.channelIndex, $0) }
        )

        var renderTasks: [ChannelFreezeTask] = []
        var targetSignatures: [FrozenChannelSignature] = []
        var desiredFrozenFileNames = Set<String>()

        for i in 0..<stemCount {
            let ch = channels[i]
            let rawPreConfig = i < preInsertConfigs.count ? preInsertConfigs[i] : nil
            let activePreConfig = ch.isPreInsertActive ? rawPreConfig : nil
            let activeEQSnapshot = Self.makeFrozenEQSignature(from: ch)

            guard activePreConfig != nil || activeEQSnapshot != nil else {
                continue
            }

            guard let origURL = originalStemURLsByChannel[i] ?? ch.currentFile?.url,
                  let sourceBuffer = ch.loadedPCMBuffer,
                  sourceBuffer.frameLength > 0 else {
                continue
            }

            let frozenURL = Self.frozenFileURL(forOriginalURL: origURL, packFolderURL: folderURL)
            desiredFrozenFileNames.insert(frozenURL.lastPathComponent)

            let (fileSize, modTime) = Self.sourceFileFingerprint(for: origURL)
            let signature = FrozenChannelSignature(
                channelIndex: i,
                stemFileName: origURL.lastPathComponent,
                sourceFileSize: fileSize,
                sourceModificationTimestamp: modTime,
                isPreInsertActive: activePreConfig != nil,
                preInsertConfig: activePreConfig,
                eqSnapshot: activeEQSnapshot
            )
            targetSignatures.append(signature)

            let frozenExists = fm.fileExists(atPath: frozenURL.path)
            if frozenExists,
               let previousSignature = existingByChannel[i],
               Self.frozenSignaturesMatch(previousSignature, signature) {
                continue
            }

            renderTasks.append(ChannelFreezeTask(
                channelIndex: i,
                originalURL: origURL,
                sourceBuffer: sourceBuffer,
                eqSnapshot: activeEQSnapshot,
                preInsertConfig: activePreConfig
            ))
        }

        let frozenDir = Self.frozenFolderURL(for: folderURL)
        var staleFrozenURLs: [URL] = []
        if let existingFiles = try? fm.contentsOfDirectory(
            at: frozenDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in existingFiles where url.pathExtension.lowercased() == "wav" {
                if !desiredFrozenFileNames.contains(url.lastPathComponent) {
                    staleFrozenURLs.append(url)
                }
            }
        }

        let manifestChanged: Bool
        if targetSignatures.isEmpty {
            manifestChanged = (existingManifest != nil)
        } else if let existing = existingManifest,
                  existing.channels.count == targetSignatures.count {
            manifestChanged = !zip(existing.channels, targetSignatures).allSatisfy {
                Self.frozenSignaturesMatch($0, $1)
            }
        } else {
            manifestChanged = true
        }

        return FreezePlan(
            renderTasks: renderTasks,
            targetSignatures: targetSignatures,
            desiredFrozenFileNames: desiredFrozenFileNames,
            staleFrozenURLs: staleFrozenURLs,
            manifestChanged: manifestChanged
        )
    }

    func setOperatingMode(_ newMode: MixerOperatingMode) {
        guard newMode != operatingMode, !isLoadingPack, !isFreezingPack else {
            return
        }

        if isPlaying {
            stopAll()
        }

        if newMode == .liveSet {
            guard loadedPackURL != nil else {
                operatingMode = .liveSet
                return
            }

            // Salva configurazione corrente (metadata.json) e applica solo eventuali freeze Pre-Insert necessari.
            // Se nessun Pre-Insert è cambiato, nessun file _frozen/*.wav viene riscritto.
            saveCurrentPackConfigurationAndFreeze { [weak self] success in
                guard let self = self, success else { return }
                self.operatingMode = .liveSet
                self.reloadActivePackForOperatingMode()
            }
        } else {
            syncLiveNonPreInsertSettingsToLoadedPackMetadata()
            operatingMode = .prepare
            if loadedPackURL != nil {
                reloadActivePackForOperatingMode()
            }
        }
    }

    private func buildChannelSettingsSnapshot(existingMeta: StemPackMetadata?) -> [ChannelEQSettings] {
        return channels.map { channel in
            let existingChannelMeta: ChannelEQSettings? = (
                existingMeta != nil && channel.index < existingMeta!.channelSettings.count
            ) ? existingMeta!.channelSettings[channel.index] : nil

            let preservedPreInsertActive: Bool?
            if operatingMode == .liveSet,
               channel.index < 6,
               let existing = existingChannelMeta,
               (channel.isUsingFrozenAudio || existing.isPreInsertActive == false) {
                preservedPreInsertActive = existing.isPreInsertActive
            } else {
                preservedPreInsertActive = channel.index < 6 ? channel.isPreInsertActive : nil
            }

            // In Live-Set l'EQ live parte spento e flat: preserviamo l'EQ Prepare salvato nel metadata.
            if operatingMode == .liveSet, let existing = existingChannelMeta {
                // Il Gain in Live-Set è solo un trim live (parte da 0 dB): non sovrascrive il Gain Prepare salvato.
                return ChannelEQSettings(
                    gainDB: existing.gainDB,
                    lowGainDB: existing.lowGainDB,
                    midGainDB: existing.midGainDB,
                    highGainDB: existing.highGainDB,
                    isEQEnabled: existing.isEQEnabled,
                    lowFreqHz: existing.lowFreqHz,
                    lowBandwidth: existing.lowBandwidth,
                    lfBell: existing.lfBell,
                    lmfGainDB: existing.lmfGainDB,
                    lmfFreqHz: existing.lmfFreqHz,
                    lmfQ: existing.lmfQ,
                    hmfGainDB: existing.hmfGainDB,
                    hmfFreqHz: existing.hmfFreqHz,
                    hmfQ: existing.hmfQ,
                    midFreqHz: existing.midFreqHz,
                    midBandwidth: existing.midBandwidth,
                    highFreqHz: existing.highFreqHz,
                    highBandwidth: existing.highBandwidth,
                    hfBell: existing.hfBell,
                    isPreInsertActive: preservedPreInsertActive,
                    trackShiftBeats: channel.trackShiftBeats,
                    isLooping: channel.isLooping,
                    isInsertActive: channel.isInsertActive,
                    aux1Send: nil, // mandate AUX: seguono il controller, non il pack
                    aux2Send: nil,
                    pan: Float(channel.panValue)
                )
            }

            return ChannelEQSettings(
                gainDB: Float(channel.gainValue),
                lowGainDB: Float(channel.lfGainDB),
                highGainDB: Float(channel.hfGainDB),
                isEQEnabled: channel.isEQEnabled,
                lowFreqHz: Float(channel.lfFreqHz),
                lfBell: channel.isLFBell,
                lmfGainDB: Float(channel.lmfGainDB),
                lmfFreqHz: Float(channel.lmfFreqHz),
                lmfQ: Float(channel.lmfQ),
                hmfGainDB: Float(channel.hmfGainDB),
                hmfFreqHz: Float(channel.hmfFreqHz),
                hmfQ: Float(channel.hmfQ),
                highFreqHz: Float(channel.hfFreqHz),
                hfBell: channel.isHFBell,
                isPreInsertActive: preservedPreInsertActive,
                trackShiftBeats: channel.trackShiftBeats,
                isLooping: channel.isLooping,
                isInsertActive: channel.isInsertActive,
                aux1Send: nil, // mandate AUX: seguono il controller, non il pack
                aux2Send: nil,
                pan: Float(channel.panValue)
            )
        }
    }

    private func syncLiveNonPreInsertSettingsToLoadedPackMetadata() {
        guard let folderURL = loadedPackURL,
              let idx = availablePacks.firstIndex(where: { $0.folderURL == folderURL }) else {
            return
        }

        let existingMeta = availablePacks[idx].metadata
        availablePacks[idx].metadata = StemPackMetadata(
            packName: existingMeta.packName,
            bpm: activePackBPM,
            isBPMVerified: true,
            channelSettings: buildChannelSettingsSnapshot(existingMeta: existingMeta),
            aux1FX: captureFXSlotConfiguration(
                aux: 1,
                builtInType: aux1EffectType,
                builtInNode: aux1FXNode,
                customNode: aux1CustomFXNode,
                pluginName: aux1PluginName
            ),
            aux2FX: captureFXSlotConfiguration(
                aux: 2,
                builtInType: aux2EffectType,
                builtInNode: aux2FXNode,
                customNode: aux2CustomFXNode,
                pluginName: aux2PluginName
            ),
            padFX: nil,
            channelPreInsertFX: existingMeta.channelPreInsertFX,
            channelInsertFX: channels.map { channel in
                captureOptionalFXSlotConfiguration(
                    node: channel.insertFXNode,
                    pluginName: channel.insertPluginName
                )
            },
            // Master FX: impostazione di sessione, mai salvata nei pack.
            masterFX: nil,
            leadingTrimSeconds: activePackTrimSeconds > 0.0 ? activePackTrimSeconds : nil
        )
    }

    private func reloadActivePackForOperatingMode() {
        guard let folderURL = loadedPackURL else { return }
        if let pack = availablePacks.first(where: { $0.folderURL == folderURL }) {
            loadStemPack(pack)
        }
    }

    func saveCurrentPackConfiguration() {
        saveCurrentPackConfigurationAndFreeze(onComplete: nil)
    }

    func saveCurrentPackConfigurationAndFreeze(onComplete: ((Bool) -> Void)? = nil) {
        // Il Master FX non va nel pack, ma "Salva" ricorda anche le sue impostazioni.
        persistMasterFX()
        guard !isFreezingPack else {
            onComplete?(false)
            return
        }

        guard let folderURL = loadedPackURL else {
            packSaveIsError = true
            packSaveMessage = "Nessun pack caricato da salvare."
            onComplete?(false)
            return
        }

        let packIndex = availablePacks.firstIndex { $0.folderURL == folderURL }
        let existingMeta = packIndex.map { availablePacks[$0].metadata }

        let channelSettings = buildChannelSettingsSnapshot(existingMeta: existingMeta)

        let channelPreInsertConfigs: [FXSlotConfiguration?] = channels.map { channel in
            if channel.index >= 6 {
                return nil
            }
            if operatingMode == .liveSet,
               let existingPre = existingMeta?.channelPreInsertFX,
               channel.index < existingPre.count,
               let existingSettings = existingMeta?.channelSettings,
               channel.index < existingSettings.count,
               (channel.isUsingFrozenAudio || existingSettings[channel.index].isPreInsertActive == false) {
                return existingPre[channel.index]
            }
            return captureOptionalFXSlotConfiguration(
                node: channel.preInsertFXNode,
                pluginName: channel.preInsertPluginName
            )
        }

        let channelInsertConfigs: [FXSlotConfiguration?] = channels.map { channel in
            captureOptionalFXSlotConfiguration(
                node: channel.insertFXNode,
                pluginName: channel.insertPluginName
            )
        }

        let metadata = StemPackMetadata(
            packName: existingMeta?.packName ?? loadedPackName,
            bpm: activePackBPM,
            isBPMVerified: true,
            channelSettings: channelSettings,
            aux1FX: captureFXSlotConfiguration(
                aux: 1,
                builtInType: aux1EffectType,
                builtInNode: aux1FXNode,
                customNode: aux1CustomFXNode,
                pluginName: aux1PluginName
            ),
            aux2FX: captureFXSlotConfiguration(
                aux: 2,
                builtInType: aux2EffectType,
                builtInNode: aux2FXNode,
                customNode: aux2CustomFXNode,
                pluginName: aux2PluginName
            ),
            padFX: nil,
            channelPreInsertFX: channelPreInsertConfigs,
            channelInsertFX: channelInsertConfigs,
            // Master FX: impostazione di sessione, mai salvata nei pack.
            masterFX: nil,
            leadingTrimSeconds: activePackTrimSeconds > 0.0 ? activePackTrimSeconds : nil
        )

        let metaURL = folderURL.appendingPathComponent("metadata.json")

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(metadata)
            try data.write(to: metaURL, options: .atomic)

            if let idx = packIndex {
                availablePacks[idx].metadata = metadata
            }

            print("[STEMPACKS] Configurazione salvata in \(metaURL.path)")
        } catch {
            packSaveIsError = true
            packSaveMessage = "Errore salvataggio: \(error.localizedDescription)"
            print("[STEMPACKS SAVE ERROR] \(error)")
            onComplete?(false)
            return
        }

        if operatingMode == .prepare {
            freezeCurrentPackStems(
                folderURL: folderURL,
                packName: metadata.packName,
                preInsertConfigs: channelPreInsertConfigs,
                onComplete: onComplete
            )
        } else {
            packSaveIsError = false
            packSaveMessage = "Config Live-Set salvata per '\(metadata.packName)'"
            onComplete?(true)
        }
    }

    private struct ChannelFreezeTask {
        let channelIndex: Int
        let originalURL: URL
        let sourceBuffer: AVAudioPCMBuffer
        let eqSnapshot: FrozenEQSignature?
        let preInsertConfig: FXSlotConfiguration?
    }

    private func freezeCurrentPackStems(
        folderURL: URL,
        packName: String,
        preInsertConfigs: [FXSlotConfiguration?],
        onComplete: ((Bool) -> Void)?
    ) {
        let stemCount = min(6, channels.count)
        var newPreStates = [Data?](repeating: nil, count: 6)
        for i in 0..<stemCount {
            let preConfig = i < preInsertConfigs.count ? preInsertConfigs[i] : nil
            newPreStates[i] = channels[i].isPreInsertActive ? preConfig?.fullStateData : nil
        }

        let plan = computeFreezePlan(folderURL: folderURL, preInsertConfigs: preInsertConfigs)
        let hasFrozenOutput = !plan.desiredFrozenFileNames.isEmpty

        // Nessuna modifica a EQ / Pre-Insert né file mancanti: NON riscrivere _frozen/*.wav!
        if plan.renderTasks.isEmpty && plan.staleFrozenURLs.isEmpty && !plan.manifestChanged {
            lastFrozenPreInsertStates = newPreStates
            hasUnfrozenPrepareChanges = false
            if let idx = availablePacks.firstIndex(where: { $0.folderURL == folderURL }) {
                availablePacks[idx].hasFrozenAudio = hasFrozenOutput
            }
            packSaveIsError = false
            packSaveMessage = hasFrozenOutput
                ? "Config salvata per '\(packName)' (file freezati già aggiornati)."
                : "Config salvata per '\(packName)' (nessun EQ o Pre-Insert attivo da freezare)."
            onComplete?(true)
            return
        }

        // Rimossi/bypassati tutti o alcuni EQ/Pre-Insert, ma nessun canale nuovo/modificato da renderizzare.
        if plan.renderTasks.isEmpty {
            let fm = FileManager.default
            for staleURL in plan.staleFrozenURLs {
                try? fm.removeItem(at: staleURL)
            }
            if plan.targetSignatures.isEmpty {
                try? fm.removeItem(at: Self.manifestFileURL(for: folderURL))
                Self.cleanupEmptyFrozenFolderIfNeeded(for: folderURL)
            } else if let manifestErr = Self.writeFrozenManifest(
                FrozenPackManifest(channels: plan.targetSignatures),
                to: folderURL
            ) {
                packSaveIsError = true
                packSaveMessage = manifestErr
                onComplete?(false)
                return
            }

            lastFrozenPreInsertStates = newPreStates
            hasUnfrozenPrepareChanges = false
            if let idx = availablePacks.firstIndex(where: { $0.folderURL == folderURL }) {
                availablePacks[idx].hasFrozenAudio = hasFrozenOutput
            }
            packSaveIsError = false
            packSaveMessage = hasFrozenOutput
                ? "Config salvata per '\(packName)' (aggiornato indice _frozen)."
                : "Config salvata per '\(packName)' (file _frozen non più necessari rimossi)."
            onComplete?(true)
            return
        }

        let tasks = plan.renderTasks
        let staleURLs = plan.staleFrozenURLs
        let targetSignatures = plan.targetSignatures
        let expectedPackGen = packLoadGeneration
        let targetPackURL = folderURL

        isFreezingPack = true
        freezeStatusMessage = "Freezing EQ/Pre-Insert 0/\(tasks.count)..."
        packSaveIsError = false
        packSaveMessage = "Freeze EQ + Pre-Insert in corso per '\(packName)'..."

        packFreezeQueue.async { [weak self] in
            guard let self = self else { return }

            let fm = FileManager.default
            let frozenDir = Self.frozenFolderURL(for: targetPackURL)

            do {
                try fm.createDirectory(at: frozenDir, withIntermediateDirectories: true)
            } catch {
                DispatchQueue.main.async {
                    self.isFreezingPack = false
                    self.freezeStatusMessage = nil
                    self.packSaveIsError = true
                    self.packSaveMessage = "Errore creazione cartella _frozen: \(error.localizedDescription)"
                    onComplete?(false)
                }
                return
            }

            var renderedCount = 0
            var firstError: String?

            for (idx, task) in tasks.enumerated() {
                let stemBase = task.originalURL.deletingPathExtension().lastPathComponent
                let frozenURL = Self.frozenFileURL(forOriginalURL: task.originalURL, packFolderURL: targetPackURL)

                DispatchQueue.main.async {
                    self.freezeStatusMessage = "Freeze CH\(task.channelIndex + 1) (\(idx + 1)/\(tasks.count)): \(stemBase)"
                }

                let renderResult = self.renderFrozenStemBuffer(for: task)
                if let err = renderResult.error {
                    firstError = "CH\(task.channelIndex + 1): \(err)"
                    break
                }

                guard let renderedBuffer = renderResult.buffer else {
                    firstError = "CH\(task.channelIndex + 1): buffer renderizzato vuoto."
                    break
                }

                if let writeError = Self.writeFrozenWAVBuffer(renderedBuffer, to: frozenURL) {
                    firstError = "CH\(task.channelIndex + 1): \(writeError)"
                    break
                }

                renderedCount += 1
            }

            if firstError == nil {
                for staleURL in staleURLs {
                    try? fm.removeItem(at: staleURL)
                }

                if targetSignatures.isEmpty {
                    try? fm.removeItem(at: Self.manifestFileURL(for: targetPackURL))
                    Self.cleanupEmptyFrozenFolderIfNeeded(for: targetPackURL)
                } else if let manifestErr = Self.writeFrozenManifest(
                    FrozenPackManifest(channels: targetSignatures),
                    to: targetPackURL
                ) {
                    firstError = manifestErr
                }
            }

            DispatchQueue.main.async {
                self.isFreezingPack = false
                self.freezeStatusMessage = nil

                if let err = firstError {
                    self.packSaveIsError = true
                    self.packSaveMessage = "Errore freeze: \(err)"
                    print("[FREEZE ERROR] \(err)")
                    onComplete?(false)
                    return
                }

                if self.loadedPackURL == targetPackURL && self.packLoadGeneration == expectedPackGen {
                    self.lastFrozenPreInsertStates = newPreStates
                    self.hasUnfrozenPrepareChanges = false
                }

                if let idx = self.availablePacks.firstIndex(where: { $0.folderURL == targetPackURL }) {
                    self.availablePacks[idx].hasFrozenAudio = hasFrozenOutput
                }

                self.packSaveIsError = false
                self.packSaveMessage = "Salvate & Freezate \(renderedCount) tracce (EQ / Pre-Insert) per '\(packName)'."
                print("[FREEZE] Completato freeze EQ/Pre-Insert di \(renderedCount) tracce in \(frozenDir.path)")
                onComplete?(true)
            }
        }
    }

    private func renderFrozenStemBuffer(for task: ChannelFreezeTask) -> (buffer: AVAudioPCMBuffer?, error: String?) {
        let renderFormat = AudioChannelStrip.targetFormat
        let sampleRate = renderFormat.sampleRate
        let totalSourceFrames = Int(task.sourceBuffer.frameLength)
        guard totalSourceFrames > 0 else {
            return (nil, "Buffer sorgente vuoto.")
        }
        guard task.eqSnapshot != nil || task.preInsertConfig != nil else {
            return (nil, "Nessun processamento EQ o Pre-Insert da renderizzare.")
        }

        let maxFrames: AVAudioFrameCount = 4096

        var offlineEQ: AVAudioUnitEQ?
        if let eq = task.eqSnapshot {
            let eqUnit = AVAudioUnitEQ(numberOfBands: 4)
            AudioChannelStrip.configureSSL4000EQBands(
                on: eqUnit,
                isEQEnabled: eq.isEQEnabled,
                lfGainDB: Double(eq.lfGainDB),
                lfFreqHz: Double(eq.lfFreqHz),
                isLFBell: eq.lfBell,
                lmfGainDB: Double(eq.lmfGainDB),
                lmfFreqHz: Double(eq.lmfFreqHz),
                lmfQ: Double(eq.lmfQ),
                hmfGainDB: Double(eq.hmfGainDB),
                hmfFreqHz: Double(eq.hmfFreqHz),
                hmfQ: Double(eq.hmfQ),
                hfGainDB: Double(eq.hfGainDB),
                hfFreqHz: Double(eq.hfFreqHz),
                isHFBell: eq.hfBell
            )
            // Gain del canale incluso nel freeze (stessa posizione del live: EQ+Gain -> Pre-Insert).
            eqUnit.globalGain = max(-12.0, min(12.0, eq.gainDB ?? 0.0))
            eqUnit.bypass = false
            if eqUnit.auAudioUnit.maximumFramesToRender < maxFrames {
                eqUnit.auAudioUnit.maximumFramesToRender = maxFrames
            }
            offlineEQ = eqUnit
        }

        var offlinePreUnit: AVAudioUnit?
        var offlinePreInFmt: AVAudioFormat?
        var offlinePreOutFmt: AVAudioFormat?

        if let preConfig = task.preInsertConfig {
            if let descData = preConfig.componentDescription {
                let desc = AudioComponentDescription(
                    componentType: descData.componentType,
                    componentSubType: descData.componentSubType,
                    componentManufacturer: descData.componentManufacturer,
                    componentFlags: 0,
                    componentFlagsMask: 0
                )

                let sem = DispatchSemaphore(value: 0)
                var instantiatedUnit: AVAudioUnit?
                var instantiateError: Error?

                AVAudioUnit.instantiate(with: desc, options: []) { unit, error in
                    instantiatedUnit = unit
                    instantiateError = error
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 15.0)

                if let err = instantiateError {
                    return (nil, "Plugin Pre-Insert non istanziabile: \(err.localizedDescription)")
                }
                guard let unit = instantiatedUnit else {
                    return (nil, "Timeout istanziazione plugin Pre-Insert '\(preConfig.pluginName ?? "AU")'.")
                }

                switch negotiatePluginFormats(for: unit, engineSampleRate: sampleRate) {
                case .valid(let inFmt, let outFmt):
                    applyFullState(preConfig.fullStateData, to: unit, parameterValues: preConfig.parameterValues)
                    applyBuiltInFXParameters(preConfig.builtInParameters, to: unit)
                    unit.auAudioUnit.shouldBypassEffect = false
                    if unit.auAudioUnit.maximumFramesToRender < maxFrames {
                        unit.auAudioUnit.maximumFramesToRender = maxFrames
                    }
                    offlinePreUnit = unit
                    offlinePreInFmt = inFmt
                    offlinePreOutFmt = outFmt
                case .invalid(let reason):
                    return (nil, reason)
                }
            } else {
                let builtInType = AuxEffectType(rawValue: preConfig.builtInEffectRawValue) ?? .reverb
                let unit = makeAuxEffectNode(for: builtInType, aux: 0, reverbPreset: .largeHall)
                applyFullState(preConfig.fullStateData, to: unit, parameterValues: preConfig.parameterValues)
                applyBuiltInFXParameters(preConfig.builtInParameters, to: unit)
                unit.auAudioUnit.shouldBypassEffect = false
                if unit.auAudioUnit.maximumFramesToRender < maxFrames {
                    unit.auAudioUnit.maximumFramesToRender = maxFrames
                }
                offlinePreUnit = unit
                offlinePreInFmt = validatedPluginFormat(unit.inputFormat(forBus: 0))
                offlinePreOutFmt = validatedPluginFormat(unit.outputFormat(forBus: 0))
            }
        }

        let offlineEngine = AVAudioEngine()
        let offlinePlayer = AVAudioPlayerNode()
        let preInAdapter = AVAudioMixerNode()
        let preOutAdapter = AVAudioMixerNode()

        offlineEngine.attach(offlinePlayer)
        if let eqUnit = offlineEQ {
            offlineEngine.attach(eqUnit)
        }
        if let preUnit = offlinePreUnit {
            offlineEngine.attach(preInAdapter)
            offlineEngine.attach(preUnit)
            offlineEngine.attach(preOutAdapter)
            preInAdapter.outputVolume = 1.0
            preOutAdapter.outputVolume = 1.0
        }

        var upstreamNode: AVAudioNode = offlinePlayer
        if let eqUnit = offlineEQ {
            offlineEngine.connect(upstreamNode, to: eqUnit, format: renderFormat)
            upstreamNode = eqUnit
        }
        if let preUnit = offlinePreUnit,
           let preInFmt = offlinePreInFmt,
           let preOutFmt = offlinePreOutFmt {
            offlineEngine.connect(upstreamNode, to: preInAdapter, format: renderFormat)
            offlineEngine.connect(preInAdapter, to: preUnit, format: preInFmt)
            offlineEngine.connect(preUnit, to: preOutAdapter, format: preOutFmt)
            upstreamNode = preOutAdapter
        }

        offlineEngine.connect(upstreamNode, to: offlineEngine.mainMixerNode, format: renderFormat)
        offlineEngine.connect(offlineEngine.mainMixerNode, to: offlineEngine.outputNode, format: renderFormat)
        offlineEngine.mainMixerNode.outputVolume = 1.0

        do {
            try offlineEngine.enableManualRenderingMode(.offline, format: renderFormat, maximumFrameCount: maxFrames)
            offlineEngine.prepare()
            try offlineEngine.start()
        } catch {
            return (nil, "Errore avvio offline engine: \(error.localizedDescription)")
        }

        // Alcuni plugin riportano i parametri ai default quando vengono inizializzati
        // dall'engine: riapplica stato + parametri salvati prima di renderizzare.
        if let preUnit = offlinePreUnit, let preConfig = task.preInsertConfig {
            applyFullState(preConfig.fullStateData, to: preUnit, parameterValues: preConfig.parameterValues)
            applyBuiltInFXParameters(preConfig.builtInParameters, to: preUnit)
            preUnit.auAudioUnit.shouldBypassEffect = false
        }

        defer {
            offlinePlayer.stop()
            offlineEngine.stop()
            offlineEngine.disableManualRenderingMode()
        }

        let eqLatency = offlineEQ.map { Int(($0.auAudioUnit.latency * sampleRate).rounded()) } ?? 0
        let pluginLatency = offlinePreUnit.map { Int(($0.auAudioUnit.latency * sampleRate).rounded()) } ?? 0
        let latencyFrames = max(0, eqLatency + pluginLatency)

        offlinePlayer.volume = 1.0
        offlinePlayer.scheduleBuffer(task.sourceBuffer, at: nil, options: [], completionHandler: nil)

        let tailFrames = latencyFrames + Int(maxFrames) * 2
        if tailFrames > 0,
           let tailCount = AVAudioFrameCount(exactly: tailFrames),
           let silenceTail = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: tailCount),
           let tailData = silenceTail.floatChannelData {
            let zeroBytes = Int(tailCount) * MemoryLayout<Float>.size
            for ch in 0..<Int(renderFormat.channelCount) {
                memset(tailData[ch], 0, zeroBytes)
            }
            silenceTail.frameLength = tailCount
            offlinePlayer.scheduleBuffer(silenceTail, at: nil, options: [], completionHandler: nil)
        }

        offlinePlayer.play()

        guard let outCapacity = AVAudioFrameCount(exactly: totalSourceFrames),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: outCapacity),
              let outChannels = outBuffer.floatChannelData,
              let scratch = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: maxFrames),
              let scratchChannels = scratch.floatChannelData else {
            return (nil, "Memoria insufficiente per il buffer di freeze.")
        }
        outBuffer.frameLength = outCapacity

        let channelCount = Int(renderFormat.channelCount)
        var framesToDiscard = latencyFrames
        var writtenFrames = 0
        let totalToRender = totalSourceFrames + latencyFrames
        var renderedSoFar = 0

        while writtenFrames < totalSourceFrames {
            let remainingNeeded = totalToRender - renderedSoFar
            let framesThisCall = min(maxFrames, AVAudioFrameCount(max(1, remainingNeeded)))
            scratch.frameLength = 0

            do {
                let status = try offlineEngine.renderOffline(framesThisCall, to: scratch)
                if status == .error {
                    return (nil, "Errore di rendering offline AU.")
                }

                let produced = Int(scratch.frameLength)
                if produced == 0 {
                    if status == .insufficientDataFromInputNode {
                        return (nil, "Rendering offline incompleto: input esaurito dopo \(writtenFrames)/\(totalSourceFrames) frame.")
                    }
                    return (nil, "Rendering offline senza avanzamento (stato \(status)) dopo \(writtenFrames)/\(totalSourceFrames) frame.")
                }

                renderedSoFar += produced

                var srcOffset = 0
                if framesToDiscard > 0 {
                    let drop = min(framesToDiscard, produced)
                    framesToDiscard -= drop
                    srcOffset += drop
                }

                let available = produced - srcOffset
                if available > 0 && writtenFrames < totalSourceFrames {
                    let copyCount = min(available, totalSourceFrames - writtenFrames)
                    let byteCount = copyCount * MemoryLayout<Float>.size
                    for ch in 0..<channelCount {
                        memcpy(
                            outChannels[ch].advanced(by: writtenFrames),
                            scratchChannels[ch].advanced(by: srcOffset),
                            byteCount
                        )
                    }
                    writtenFrames += copyCount
                }
            } catch {
                return (nil, "Errore renderOffline: \(error.localizedDescription)")
            }
        }

        guard writtenFrames == totalSourceFrames else {
            return (nil, "Rendering offline incompleto: prodotti \(writtenFrames) frame su \(totalSourceFrames). Il WAV freezed non verrà salvato.")
        }

        return (outBuffer, nil)
    }

    private static func writeFrozenWAVBuffer(_ buffer: AVAudioPCMBuffer, to destinationURL: URL) -> String? {
        let folder = destinationURL.deletingLastPathComponent()
        let tempURL = folder.appendingPathComponent(".__freeze_\(UUID().uuidString).wav")
        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: buffer.format.sampleRate,
            AVNumberOfChannelsKey: Int(buffer.format.channelCount),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        do {
            do {
                let outFile = try AVAudioFile(forWriting: tempURL, settings: wavSettings)
                try outFile.write(from: buffer)
            }
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            }
            return nil
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return "Impossibile scrivere file freezed '\(destinationURL.lastPathComponent)': \(error.localizedDescription)"
        }
    }

    private func refreshHasLoadedStemState() {
        hasAnyLoadedStem = channels.prefix(6).contains { $0.currentFile != nil }
    }

    private func persistLeadingTrimForLoadedPack(_ trimSeconds: Double?) {
        guard let folderURL = loadedPackURL else { return }

        let packIndex = availablePacks.firstIndex { $0.folderURL == folderURL }
        var metadata = packIndex.map { availablePacks[$0].metadata } ?? StemPackMetadata(
            packName: loadedPackName,
            bpm: activePackBPM,
            channelSettings: []
        )

        metadata.leadingTrimSeconds = trimSeconds
        let metaURL = folderURL.appendingPathComponent("metadata.json")

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(metadata)
            try data.write(to: metaURL, options: .atomic)

            if let idx = packIndex {
                availablePacks[idx].metadata = metadata
            }
        } catch {
            print("[STEMPACKS TRIM WARN] Impossibile salvare leadingTrimSeconds: \(error.localizedDescription)")
        }
    }

    private func persistTrackShiftForLoadedPack(markBPMVerified: Bool = false) {
        guard let folderURL = loadedPackURL else { return }

        let packIndex = availablePacks.firstIndex { $0.folderURL == folderURL }
        var metadata = packIndex.map { availablePacks[$0].metadata } ?? StemPackMetadata(
            packName: loadedPackName,
            bpm: activePackBPM,
            channelSettings: []
        )

        metadata.bpm = activePackBPM
        if markBPMVerified {
            metadata.isBPMVerified = true
        }

        var updatedSettings = metadata.channelSettings
        if updatedSettings.count < channels.count {
            let snapshot = buildChannelSettingsSnapshot(existingMeta: metadata)
            for i in updatedSettings.count..<channels.count {
                updatedSettings.append(snapshot[i])
            }
        }

        for i in 0..<channels.count {
            updatedSettings[i].trackShiftBeats = channels[i].trackShiftBeats
            updatedSettings[i].isLooping = channels[i].isLooping
        }
        metadata.channelSettings = updatedSettings

        let metaURL = folderURL.appendingPathComponent("metadata.json")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(metadata)
            try data.write(to: metaURL, options: .atomic)

            if let idx = packIndex {
                availablePacks[idx].metadata = metadata
            }
        } catch {
            print("[STEMPACKS SHIFT WARN] Impossibile salvare impostazioni canale: \(error.localizedDescription)")
        }
    }

    private func resolveLiveTimelineSyncTarget(excluding excludedIndex: Int? = nil) -> (hostTime: UInt64, frame: AVAudioFramePosition)? {
        guard isPlaying else { return nil }
        let nowHostTime = mach_absolute_time()
        let leadSeconds = 0.06
        let targetHostTime = nowHostTime + AVAudioTime.hostTime(forSeconds: leadSeconds)

        for i in 0..<min(6, channels.count) {
            if let excludedIndex = excludedIndex, i == excludedIndex {
                continue
            }
            if let targetFrame = channels[i].currentTimelineFrame(atHostTime: targetHostTime) {
                return (targetHostTime, targetFrame)
            }
        }

        if let excludedIndex = excludedIndex,
           excludedIndex >= 0,
           excludedIndex < channels.count,
           let targetFrame = channels[excludedIndex].currentTimelineFrame(atHostTime: targetHostTime) {
            return (targetHostTime, targetFrame)
        }

        return nil
    }

    private func activePausedTimelineFrame(excluding excludedIndex: Int? = nil) -> AVAudioFramePosition? {
        for i in 0..<min(6, channels.count) {
            if let excludedIndex = excludedIndex, i == excludedIndex {
                continue
            }
            if let paused = channels[i].currentPausedFrame {
                return paused
            }
        }

        if let excludedIndex = excludedIndex,
           excludedIndex >= 0,
           excludedIndex < channels.count {
            return channels[excludedIndex].currentPausedFrame
        }

        return nil
    }

    func shiftChannel(at index: Int, byBeats deltaBeats: Int) {
        guard index >= 0 && index < min(6, channels.count), deltaBeats != 0 else { return }
        let channel = channels[index]
        let newBeats = channel.trackShiftBeats + deltaBeats
        let syncTarget = resolveLiveTimelineSyncTarget(excluding: index)
        let fallbackPaused = syncTarget == nil ? activePausedTimelineFrame(excluding: index) : nil

        channel.applyTrackShiftChange(
            beats: newBeats,
            bpm: activePackBPM,
            syncTargetHostTime: syncTarget?.hostTime,
            targetTimelineFrame: syncTarget?.frame,
            fallbackPausedFrame: fallbackPaused
        )

        persistTrackShiftForLoadedPack()
        let formatted = newBeats > 0 ? "+\(newBeats)/4" : (newBeats < 0 ? "\(newBeats)/4" : "0")
        print("[TRACK SHIFT] CH \(index + 1): \(formatted) (BPM \(String(format: "%.2f", activePackBPM)))")
    }

    func resetChannelShift(at index: Int) {
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        guard channel.trackShiftBeats != 0 else { return }
        let syncTarget = resolveLiveTimelineSyncTarget(excluding: index)
        let fallbackPaused = syncTarget == nil ? activePausedTimelineFrame(excluding: index) : nil

        channel.applyTrackShiftChange(
            beats: 0,
            bpm: activePackBPM,
            syncTargetHostTime: syncTarget?.hostTime,
            targetTimelineFrame: syncTarget?.frame,
            fallbackPausedFrame: fallbackPaused
        )

        persistTrackShiftForLoadedPack()
        print("[TRACK SHIFT] CH \(index + 1): reset a 0")
    }

    func setChannelLooping(at index: Int, isLooping: Bool) {
        guard index >= 0 && index < min(6, channels.count) else { return }
        let channel = channels[index]
        guard channel.isLooping != isLooping else { return }

        let syncTarget = resolveLiveTimelineSyncTarget(excluding: index)
        let fallbackPaused = syncTarget == nil ? activePausedTimelineFrame(excluding: index) : nil

        channel.applyLoopChange(
            isLooping: isLooping,
            syncTargetHostTime: syncTarget?.hostTime,
            targetTimelineFrame: syncTarget?.frame,
            fallbackPausedFrame: fallbackPaused
        )

        persistTrackShiftForLoadedPack()
        print("[LOOP] CH \(index + 1): \(isLooping ? "ON" : "OFF")")
    }

    func toggleChannelLoop(at index: Int) {
        guard index >= 0 && index < min(6, channels.count) else { return }
        setChannelLooping(at: index, isLooping: !channels[index].isLooping)
    }

    func updateActivePackBPM(
        _ newBPM: Double,
        markVerified: Bool = true,
        persistImmediately: Bool = true
    ) {
        let roundedBPM = (newBPM * 100.0).rounded() / 100.0
        let clampedBPM = max(30.0, min(280.0, roundedBPM))
        guard abs(clampedBPM - activePackBPM) >= 0.005 else {
            if markVerified, let folderURL = loadedPackURL,
               let idx = availablePacks.firstIndex(where: { $0.folderURL == folderURL }),
               availablePacks[idx].metadata.isBPMVerified != true {
                availablePacks[idx].metadata.isBPMVerified = true
                if persistImmediately {
                    persistTrackShiftForLoadedPack(markBPMVerified: true)
                }
            }
            return
        }
        activePackBPM = clampedBPM

        if let folderURL = loadedPackURL,
           let idx = availablePacks.firstIndex(where: { $0.folderURL == folderURL }) {
            availablePacks[idx].metadata.bpm = clampedBPM
            if markVerified {
                availablePacks[idx].metadata.isBPMVerified = true
            }
        }

        let syncTarget = resolveLiveTimelineSyncTarget()
        let fallbackPaused = syncTarget == nil ? activePausedTimelineFrame() : nil
        for i in 0..<channels.count {
            let ch = channels[i]
            if i < 6 && ch.trackShiftBeats != 0 {
                ch.applyTrackShiftChange(
                    beats: ch.trackShiftBeats,
                    bpm: clampedBPM,
                    syncTargetHostTime: syncTarget?.hostTime,
                    targetTimelineFrame: syncTarget?.frame,
                    fallbackPausedFrame: fallbackPaused
                )
            } else {
                ch.configureTrackShift(beats: ch.trackShiftBeats, bpm: clampedBPM)
            }
        }

        bpmPersistWorkItem?.cancel()
        if persistImmediately {
            persistTrackShiftForLoadedPack(markBPMVerified: markVerified)
        } else {
            let targetPackURL = loadedPackURL
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.loadedPackURL == targetPackURL else { return }
                self.persistTrackShiftForLoadedPack(markBPMVerified: markVerified)
            }
            bpmPersistWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
        }
    }

    func tapBPMTempo(atHostTime hostTime: UInt64 = HostTimeClock.nowTicks()) {
        if let last = bpmTapTimestamps.last {
            let elapsedSec = HostTimeClock.nanoseconds(from: last, to: hostTime) / 1_000_000_000.0
            if elapsedSec > 2.2 || elapsedSec < 0 {
                bpmTapTimestamps = [hostTime]
                return
            }
            if elapsedSec < 0.15 {
                return
            }
        }

        bpmTapTimestamps.append(hostTime)
        if bpmTapTimestamps.count > 6 {
            bpmTapTimestamps.removeFirst(bpmTapTimestamps.count - 6)
        }

        guard bpmTapTimestamps.count >= 2,
              let first = bpmTapTimestamps.first,
              let last = bpmTapTimestamps.last else {
            return
        }

        let totalSpanSec = HostTimeClock.nanoseconds(from: first, to: last) / 1_000_000_000.0
        guard totalSpanSec > 0 else { return }
        let avgBeatSec = totalSpanSec / Double(bpmTapTimestamps.count - 1)
        let rawBPM = 60.0 / avgBeatSec
        let rounded = (rawBPM * 10.0).rounded() / 10.0
        updateActivePackBPM(rounded, markVerified: true, persistImmediately: false)
        print("[BPM TAP N107] \(String(format: "%.1f", rounded)) BPM")
    }

    func recomputeActivePackBPMFromAudio() {
        let buffers = channels.prefix(6).compactMap { $0.loadedPCMBuffer }
        guard !buffers.isEmpty else { return }
        let targetPackURL = loadedPackURL
        let expectedGen = packLoadGeneration

        packDecodeQueue.async { [weak self] in
            guard let self = self else { return }
            let detected = Self.detectBPMFromAudioBuffers(buffers)
            DispatchQueue.main.async {
                guard self.packLoadGeneration == expectedGen,
                      self.loadedPackURL == targetPackURL else {
                    return
                }
                if let detected = detected {
                    self.bpmTapTimestamps.removeAll()
                    self.updateActivePackBPM(detected, markVerified: true, persistImmediately: true)
                    self.packSaveIsError = false
                    self.packSaveMessage = String(format: "BPM rilevato: %.1f", detected)
                    print("[BPM AUTO] Rilevato BPM audio: \(String(format: "%.2f", detected))")
                } else {
                    self.packSaveIsError = true
                    self.packSaveMessage = "Impossibile rilevare BPM ritmico dall'audio."
                }
            }
        }
    }

    private static func detectBPMFromAudioBuffers(_ buffers: [AVAudioPCMBuffer]) -> Double? {
        let validBuffers = buffers.filter { $0.frameLength > 0 && $0.floatChannelData != nil }
        guard !validBuffers.isEmpty else { return nil }

        let sampleRate = validBuffers.first?.format.sampleRate ?? 44100.0
        guard sampleRate >= 8000.0 else { return nil }

        var globalStartFrame = Int.max
        var globalEndFrame = 0

        for buf in validBuffers {
            guard let data = buf.floatChannelData else { continue }
            let total = Int(buf.frameLength)
            let chCount = Int(buf.format.channelCount)
            guard total > 0, chCount > 0 else { continue }

            let scanBlock = 256
            var firstActive: Int?
            var idx = 0
            while idx < total {
                let end = min(total, idx + scanBlock)
                var hit = false
                for ch in 0..<chCount {
                    let ptr = data[ch]
                    var p = idx
                    while p < end {
                        if abs(ptr[p]) >= 0.004 {
                            hit = true
                            break
                        }
                        p += 8
                    }
                    if hit { break }
                }
                if hit {
                    firstActive = idx
                    break
                }
                idx += scanBlock
            }

            guard let startIdx = firstActive else { continue }
            var lastActive = startIdx
            var backIdx = ((total - 1) / scanBlock) * scanBlock
            while backIdx >= startIdx {
                let end = min(total, backIdx + scanBlock)
                var hit = false
                for ch in 0..<chCount {
                    let ptr = data[ch]
                    var p = backIdx
                    while p < end {
                        if abs(ptr[p]) >= 0.004 {
                            hit = true
                            break
                        }
                        p += 8
                    }
                    if hit { break }
                }
                if hit {
                    lastActive = end
                    break
                }
                backIdx -= scanBlock
            }

            globalStartFrame = min(globalStartFrame, startIdx)
            globalEndFrame = max(globalEndFrame, lastActive)
        }

        guard globalStartFrame < globalEndFrame else { return nil }

        let maxWindowFrames = Int(sampleRate * 90.0)
        let analysisStart = globalStartFrame
        let rawSpan = globalEndFrame - analysisStart
        let analysisLength = min(rawSpan, maxWindowFrames)
        let hop = 256
        let numFrames = analysisLength / hop
        let frameRate = sampleRate / Double(hop)

        guard numFrames >= Int(frameRate * 6.0) else { return nil }

        let lpAlpha = Float(1.0 - exp(-2.0 * Double.pi * 180.0 / sampleRate))
        let meanWindowRadius = max(4, Int((0.145 * frameRate).rounded()))
        let minCorrLag = max(1, Int(floor(frameRate * 60.0 / 185.0)))
        let maxCorrLag = min(numFrames / 2, Int(ceil(frameRate * 60.0 / 55.0)))

        var compositeOnset = [Float](repeating: 0.0, count: numFrames)
        var contributingStems = 0

        for buf in validBuffers {
            guard let data = buf.floatChannelData else { continue }
            let bufLen = Int(buf.frameLength)
            let chCount = Int(buf.format.channelCount)
            guard chCount > 0, bufLen > analysisStart + hop else { continue }

            let availableFrames = min(numFrames, (bufLen - analysisStart) / hop)
            guard availableFrames >= Int(frameRate * 4.0) else { continue }

            let ch0 = data[0]
            let ch1 = chCount > 1 ? data[1] : data[0]
            let isStereo = chCount > 1

            var lowEnergy = [Float](repeating: 0.0, count: availableFrames)
            var highEnergy = [Float](repeating: 0.0, count: availableFrames)
            var lpState: Float = 0.0
            var maxLow: Float = 0.0
            var maxHigh: Float = 0.0

            for k in 0..<availableFrames {
                let base = analysisStart + k * hop
                var sumLowSq: Float = 0.0
                var sumHighSq: Float = 0.0
                for j in 0..<hop {
                    let s = isStereo ? 0.5 * (ch0[base + j] + ch1[base + j]) : ch0[base + j]
                    lpState += lpAlpha * (s - lpState)
                    let hp = s - lpState
                    sumLowSq += lpState * lpState
                    sumHighSq += hp * hp
                }
                let lRms = sqrtf(sumLowSq / Float(hop))
                let hRms = sqrtf(sumHighSq / Float(hop))
                lowEnergy[k] = lRms
                highEnergy[k] = hRms
                if lRms > maxLow { maxLow = lRms }
                if hRms > maxHigh { maxHigh = hRms }
            }

            guard maxLow >= 1e-4 || maxHigh >= 1e-4 else { continue }
            let lowScale: Float = maxLow > 1e-5 ? (50.0 / maxLow) : 0.0
            let highScale: Float = maxHigh > 1e-5 ? (50.0 / maxHigh) : 0.0

            var rawFlux = [Float](repeating: 0.0, count: availableFrames)
            var prevLogLow = log1pf(lowEnergy[0] * lowScale)
            var prevLogHigh = log1pf(highEnergy[0] * highScale)

            for k in 1..<availableFrames {
                let curLow = log1pf(lowEnergy[k] * lowScale)
                let curHigh = log1pf(highEnergy[k] * highScale)
                let dLow = max(0.0, curLow - prevLogLow)
                let dHigh = max(0.0, curHigh - prevLogHigh)
                rawFlux[k] = dLow * 1.15 + dHigh * 0.85
                prevLogLow = curLow
                prevLogHigh = curHigh
            }

            var prefix = [Double](repeating: 0.0, count: availableFrames + 1)
            for k in 0..<availableFrames {
                prefix[k + 1] = prefix[k] + Double(rawFlux[k])
            }

            var stemOnset = [Float](repeating: 0.0, count: availableFrames)
            var sumOnset: Double = 0.0
            var sumOnsetSq: Double = 0.0
            for k in 0..<availableFrames {
                let lo = max(0, k - meanWindowRadius)
                let hi = min(availableFrames - 1, k + meanWindowRadius)
                let count = Double(hi - lo + 1)
                let localMean = Float((prefix[hi + 1] - prefix[lo]) / count)
                let val = max(0.0, rawFlux[k] - localMean * 1.05)
                stemOnset[k] = val
                sumOnset += Double(val)
                sumOnsetSq += Double(val) * Double(val)
            }

            guard sumOnsetSq > 1e-6 else { continue }

            var peakCorr: Double = 0.0
            if minCorrLag < maxCorrLag {
                let meanStem = Float(sumOnset / Double(availableFrames))
                var centered = [Float](repeating: 0.0, count: availableFrames)
                for k in 0..<availableFrames {
                    centered[k] = stemOnset[k] - meanStem
                }
                var centeredEnergy: Float = 0.0
                centered.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        vDSP_svesq(base, 1, &centeredEnergy, vDSP_Length(availableFrames))
                    }
                }
                if centeredEnergy > 1e-6 {
                    let normDenom = Double(centeredEnergy) / Double(availableFrames)
                    centered.withUnsafeBufferPointer { ptr in
                        guard let base = ptr.baseAddress else { return }
                        for lag in minCorrLag...maxCorrLag {
                            let overlap = availableFrames - lag
                            guard overlap > 16 else { break }
                            var dot: Float = 0.0
                            vDSP_dotpr(base, 1, base.advanced(by: lag), 1, &dot, vDSP_Length(overlap))
                            let r = Double(dot) / (Double(overlap) * normDenom)
                            if r > peakCorr { peakCorr = r }
                        }
                    }
                }
            }

            let rmsOnset = sqrt(sumOnsetSq / Double(availableFrames))
            let meanOnset = sumOnset / Double(availableFrames)
            let crest = meanOnset > 1e-7 ? (rmsOnset / meanOnset) : 1.0
            let weight = Float(max(0.05, max(0.0, peakCorr) * max(0.0, peakCorr) * min(8.0, crest)))
            let invNorm = 1.0 / Float(sqrt(sumOnsetSq))

            for k in 0..<availableFrames {
                compositeOnset[k] += (stemOnset[k] * invNorm) * weight
            }
            contributingStems += 1
        }

        guard contributingStems > 0 else { return nil }

        var compSum: Double = 0.0
        for v in compositeOnset { compSum += Double(v) }
        let compMean = Float(compSum / Double(numFrames))
        var centeredComp = [Float](repeating: 0.0, count: numFrames)
        for k in 0..<numFrames {
            centeredComp[k] = compositeOnset[k] - compMean
        }

        var compEnergy: Float = 0.0
        centeredComp.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                vDSP_svesq(base, 1, &compEnergy, vDSP_Length(numFrames))
            }
        }
        guard compEnergy > 1e-6 else { return nil }

        let maxSearchLag = min(numFrames - 32, Int(ceil(frameRate * 60.0 / 55.0 * 4.0)) + 2)
        guard maxSearchLag > 10 else { return nil }

        var corr = [Double](repeating: 0.0, count: maxSearchLag + 1)
        let compVariance = Double(compEnergy) / Double(numFrames)
        centeredComp.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for lag in 1...maxSearchLag {
                let overlap = numFrames - lag
                guard overlap > 16 else { break }
                var dot: Float = 0.0
                vDSP_dotpr(base, 1, base.advanced(by: lag), 1, &dot, vDSP_Length(overlap))
                corr[lag] = Double(dot) / (Double(overlap) * compVariance)
            }
        }

        func interpCorr(_ lagFloat: Double) -> Double {
            guard lagFloat >= 1.0 && lagFloat < Double(maxSearchLag) else { return 0.0 }
            let lo = Int(floor(lagFloat))
            let hi = min(maxSearchLag, lo + 1)
            let frac = lagFloat - Double(lo)
            return corr[lo] * (1.0 - frac) + corr[hi] * frac
        }

        var bestCoarseBPM = 120.0
        var bestCoarseScore = -Double.infinity
        var bpm = 55.0
        while bpm <= 185.0001 {
            let lag = frameRate * 60.0 / bpm
            let r1 = max(0.0, interpCorr(lag))
            let r2 = max(0.0, interpCorr(lag * 2.0))
            let r4 = max(0.0, interpCorr(lag * 4.0))
            let rHalf = max(0.0, interpCorr(lag * 0.5))

            let rawComb = 1.00 * r1 + 0.70 * r2 + 0.45 * r4 + 0.25 * rHalf
            let tempoLogDist = log2(bpm / 115.0) / 0.55
            let prior = 0.88 + 0.12 * exp(-0.5 * tempoLogDist * tempoLogDist)
            let score = rawComb * prior

            if score > bestCoarseScore {
                bestCoarseScore = score
                bestCoarseBPM = bpm
            }
            bpm += 0.25
        }

        guard bestCoarseScore > 0.04 else { return nil }

        func phaseAlignmentScore(for candidateBPM: Double) -> Double {
            let periodFrames = frameRate * 60.0 / candidateBPM
            guard periodFrames >= 4.0 else { return 0.0 }
            let binCount = 24
            var bins = [Double](repeating: 0.0, count: binCount)
            var counts = [Double](repeating: 0.0, count: binCount)

            for k in 0..<numFrames {
                let phase = fmod(Double(k), periodFrames) / periodFrames
                let bin = min(binCount - 1, max(0, Int(phase * Double(binCount))))
                bins[bin] += Double(compositeOnset[k])
                counts[bin] += 1.0
            }

            var avgBins = [Double](repeating: 0.0, count: binCount)
            for b in 0..<binCount {
                avgBins[b] = counts[b] > 0 ? (bins[b] / counts[b]) : 0.0
            }

            var smoothed = [Double](repeating: 0.0, count: binCount)
            var totalSmoothed: Double = 0.0
            for b in 0..<binCount {
                let prev = avgBins[(b - 1 + binCount) % binCount]
                let cur = avgBins[b]
                let next = avgBins[(b + 1) % binCount]
                let s = 0.25 * prev + 0.50 * cur + 0.25 * next
                smoothed[b] = s
                totalSmoothed += s
            }
            guard totalSmoothed > 1e-9 else { return 0.0 }

            var sqSum: Double = 0.0
            for s in smoothed {
                let norm = s / totalSmoothed
                sqSum += norm * norm
            }
            return sqSum
        }

        var bestFineBPM = bestCoarseBPM
        var bestFineScore = -Double.infinity
        let scanLow = max(50.0, bestCoarseBPM - 2.0)
        let scanHigh = min(195.0, bestCoarseBPM + 2.0)
        var fBPM = scanLow
        while fBPM <= scanHigh + 0.0001 {
            let pScore = phaseAlignmentScore(for: fBPM)
            if pScore > bestFineScore {
                bestFineScore = pScore
                bestFineBPM = fBPM
            }
            fBPM += 0.02
        }

        let nearestInt = bestFineBPM.rounded()
        if abs(bestFineBPM - nearestInt) <= 0.15 {
            let intScore = phaseAlignmentScore(for: nearestInt)
            if intScore >= bestFineScore * 0.96 {
                return nearestInt
            }
        }

        return (bestFineBPM * 10.0).rounded() / 10.0
    }

    private static func extractBPMFromName(_ text: String) -> Double? {
        let patterns = [
            #"(?i)(?:^|[^0-9.])(\d{2,3}(?:[.,]\d{1,2})?)\s*bpm(?:\b|$)"#,
            #"(?i)\bbpm[\s_-]*(\d{2,3}(?:[.,]\d{1,2})?)(?:[^0-9.]|$)"#
        ]
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            if let match = regex.firstMatch(in: text, options: [], range: fullRange),
               match.numberOfRanges > 1 {
                let capRange = match.range(at: 1)
                guard capRange.location != NSNotFound else { continue }
                let raw = nsText.substring(with: capRange).replacingOccurrences(of: ",", with: ".")
                if let val = Double(raw), val >= 40.0 && val <= 240.0 {
                    return (val * 100.0).rounded() / 100.0
                }
            }
        }
        return nil
    }

    private static func extractBPMFromWAVAcidChunk(url: URL) -> Double? {
        guard url.pathExtension.lowercased() == "wav",
              let fileSizeNum = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              fileSizeNum >= 44 else {
            return nil
        }
        let fileSize = UInt64(fileSizeNum)
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { handle.closeFile() }

        let header = handle.readData(ofLength: 12)
        guard header.count == 12,
              String(data: header.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: header.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            return nil
        }

        var offset: UInt64 = 12
        var chunkCount = 0
        while offset + 8 <= fileSize && chunkCount < 128 {
            chunkCount += 1
            handle.seek(toFileOffset: offset)
            let chunkHeader = handle.readData(ofLength: 8)
            guard chunkHeader.count == 8 else { break }

            let chunkID = String(data: chunkHeader.subdata(in: 0..<4), encoding: .ascii) ?? ""
            let rawSize: UInt32 = chunkHeader.subdata(in: 4..<8).withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return 0 }
                var val: UInt32 = 0
                memcpy(&val, base, 4)
                return UInt32(littleEndian: val)
            }
            let dataOffset = offset + 8
            let chunkSize = UInt64(rawSize)
            if dataOffset + chunkSize > fileSize { break }

            if chunkID == "acid" && chunkSize >= 24 {
                let acidData = handle.readData(ofLength: 24)
                if acidData.count == 24 {
                    let tempoBits: UInt32 = acidData.subdata(in: 20..<24).withUnsafeBytes { buf in
                        guard let base = buf.baseAddress else { return 0 }
                        var val: UInt32 = 0
                        memcpy(&val, base, 4)
                        return UInt32(littleEndian: val)
                    }
                    let tempo = Double(Float(bitPattern: tempoBits))
                    if tempo.isFinite && tempo >= 40.0 && tempo <= 240.0 {
                        return (tempo * 100.0).rounded() / 100.0
                    }
                }
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            offset = dataOffset + paddedSize
        }
        return nil
    }

    private static func extractBPMFromAssetMetadata(url: URL) -> Double? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let items = asset.commonMetadata + asset.metadata
        for item in items {
            let keyString = [
                item.commonKey?.rawValue,
                item.identifier?.rawValue,
                item.key as? String
            ]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

            guard keyString.contains("bpm") || keyString.contains("tbpm") || keyString.contains("tmpo") || keyString.contains("tempo") else {
                continue
            }

            if let num = item.numberValue?.doubleValue, num >= 40.0 && num <= 240.0 {
                return (num * 100.0).rounded() / 100.0
            }
            if let str = item.stringValue {
                let cleaned = str.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
                if let val = Double(cleaned), val >= 40.0 && val <= 240.0 {
                    return (val * 100.0).rounded() / 100.0
                }
            }
        }
        return nil
    }

    private static func detectBPMForPack(folderURL: URL, audioFiles: [URL]) -> Double? {
        if let folderBPM = extractBPMFromName(folderURL.lastPathComponent) {
            return folderBPM
        }
        for fileURL in audioFiles.prefix(6) {
            if let nameBPM = extractBPMFromName(fileURL.deletingPathExtension().lastPathComponent) {
                return nameBPM
            }
        }
        for fileURL in audioFiles.prefix(6) {
            if let acidBPM = extractBPMFromWAVAcidChunk(url: fileURL) {
                return acidBPM
            }
            if let metaBPM = extractBPMFromAssetMetadata(url: fileURL) {
                return metaBPM
            }
        }
        return nil
    }

    func trimLoadedPackLeadingSilence(preRollSeconds: Double = 0.5) {
        let stemCount = min(6, channels.count)
        guard stemCount > 0 else { return }

        var earliest: (channelIndex: Int, frame: AVAudioFramePosition, sampleRate: Double, seconds: Double)?

        for i in 0..<stemCount {
            let channel = channels[i]
            guard channel.currentFile != nil,
                  let hit = channel.firstNonSilentFrame() else {
                continue
            }
            let sr = hit.sampleRate > 0 ? hit.sampleRate : stereoFormat.sampleRate
            let seconds = Double(hit.frame) / sr
            if earliest == nil || seconds < earliest!.seconds {
                earliest = (channelIndex: i, frame: hit.frame, sampleRate: sr, seconds: seconds)
            }
        }

        guard let firstHit = earliest else {
            packSaveIsError = true
            packSaveMessage = "Nessun segnale audio rilevato oltre la soglia di silenzio."
            return
        }

        let rawTrimSeconds = max(0.0, firstHit.seconds - preRollSeconds)
        let alignedFrame = rawTrimSeconds >= 0.01
            ? max(0, AVAudioFramePosition((rawTrimSeconds * firstHit.sampleRate).rounded()))
            : 0
        let targetTrimSeconds = alignedFrame > 0
            ? Double(alignedFrame) / firstHit.sampleRate
            : 0.0

        let wasPlaying = isPlaying
        if wasPlaying {
            stopAll()
        }

        for i in 0..<stemCount {
            channels[i].setTrimStartSeconds(targetTrimSeconds)
        }

        activePackTrimSeconds = targetTrimSeconds
        persistLeadingTrimForLoadedPack(targetTrimSeconds > 0.0 ? targetTrimSeconds : nil)

        packSaveIsError = false
        if targetTrimSeconds == 0.0 {
            packSaveMessage = String(
                format: "Nessun silenzio iniziale da tagliare (CH%d parte a %.2fs).",
                firstHit.channelIndex + 1,
                firstHit.seconds
            )
        } else {
            packSaveMessage = String(
                format: "Trim inizio a %.2fs (primo segnale CH%d a %.2fs).",
                targetTrimSeconds,
                firstHit.channelIndex + 1,
                firstHit.seconds
            )
        }

        print("[STEMPACKS TRIM] \(packSaveMessage ?? "")")

        if wasPlaying {
            playAll()
        }
    }

    func resetPackLeadingTrim() {
        let stemCount = min(6, channels.count)
        guard stemCount > 0 else { return }

        let wasPlaying = isPlaying
        if wasPlaying {
            stopAll()
        }

        for i in 0..<stemCount {
            channels[i].setTrimStartSeconds(0.0)
        }

        activePackTrimSeconds = 0.0
        persistLeadingTrimForLoadedPack(nil)
        packSaveIsError = false
        packSaveMessage = "Trim inizio azzerato (0.00s)."
        print("[STEMPACKS TRIM] \(packSaveMessage ?? "")")

        if wasPlaying {
            playAll()
        }
    }

    private func readLiveStateDictionary(for audioUnit: AVAudioUnit) -> [String: Any]? {
        var classInfoRef: Unmanaged<CFDictionary>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        let status = AudioUnitGetProperty(
            audioUnit.audioUnit,
            kAudioUnitProperty_ClassInfo,
            kAudioUnitScope_Global,
            0,
            &classInfoRef,
            &dataSize
        )
        if status == noErr,
           let cfDict = classInfoRef?.takeRetainedValue(),
           let dict = (cfDict as NSDictionary) as? [String: Any],
           !dict.isEmpty {
            return dict
        }

        return audioUnit.auAudioUnit.fullStateForDocument ?? audioUnit.auAudioUnit.fullState
    }

    private func encodeFullState(for audioUnit: AVAudioUnit) -> Data? {
        guard let stateDict = readLiveStateDictionary(for: audioUnit) else {
            print("[FX STATE WARN] Nessuno stato disponibile per '\(audioUnit.name)'")
            return nil
        }

        do {
            return try PropertyListSerialization.data(
                fromPropertyList: stateDict,
                format: .binary,
                options: 0
            )
        } catch {
            print("[FX STATE ERROR] Impossibile serializzare stato plugin '\(audioUnit.name)': \(error.localizedDescription)")
            return nil
        }
    }

    private func applyFullState(
        _ data: Data?,
        to audioUnit: AVAudioUnit,
        parameterValues: [String: Float]? = nil,
        resetAfterApply: Bool = true
    ) {
        if let data = data {
            do {
                let plist = try PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                )

                if let stateDict = plist as? [String: Any] {
                    // Ripristino simmetrico alla lettura (kAudioUnitProperty_ClassInfo):
                    // fullStateForDocument passa da ClassInfoFromDocument, che diversi
                    // plugin v2 (compressori/dinamiche inclusi) ignorano in silenzio.
                    var classInfo: CFPropertyList = stateDict as NSDictionary
                    let status = AudioUnitSetProperty(
                        audioUnit.audioUnit,
                        kAudioUnitProperty_ClassInfo,
                        kAudioUnitScope_Global,
                        0,
                        &classInfo,
                        UInt32(MemoryLayout<CFPropertyList>.size)
                    )
                    if status != noErr {
                        print("[FX STATE WARN] ClassInfo rifiutato da '\(audioUnit.name)' (\(status)), uso fullStateForDocument.")
                        audioUnit.auAudioUnit.fullStateForDocument = stateDict
                    }
                } else {
                    print("[FX STATE ERROR] Stato plugin '\(audioUnit.name)' non è un dizionario valido.")
                }
            } catch {
                print("[FX STATE ERROR] Impossibile ripristinare stato plugin '\(audioUnit.name)': \(error.localizedDescription)")
            }
        }

        applyParameterValues(parameterValues, to: audioUnit)

        if data != nil || parameterValues != nil {
            notifyAllParametersChanged(for: audioUnit)
            if resetAfterApply {
                audioUnit.reset()
            }
        }
    }

    /// Fotografa i valori correnti del parameterTree (solo parametri scrivibili e finiti).
    private func captureParameterValues(for audioUnit: AVAudioUnit) -> [String: Float]? {
        guard let tree = audioUnit.auAudioUnit.parameterTree else { return nil }
        var values: [String: Float] = [:]
        let isGlobalScopeTree = Self.isGlobalScopeV2Tree(tree)
        for param in tree.allParameters where param.flags.contains(.flag_IsWritable) {
            // param.value nei plugin AUv2 (Waves J37, ecc.) è un valore in cache
            // del bridge AUv3: se il parametro è stato girato dalla GUI del
            // plugin la cache può essere vecchia. Il valore salvato veniva poi
            // riapplicato DOPO il ClassInfo (corretto) e lo sovrascriveva:
            // in Live-Set il delay del J37 tornava ai valori precedenti.
            // Leggiamo quindi il valore vivo con AudioUnitGetParameter.
            var value = param.value
            if isGlobalScopeTree {
                var live: AudioUnitParameterValue = 0
                let status = AudioUnitGetParameter(
                    audioUnit.audioUnit,
                    AudioUnitParameterID(truncatingIfNeeded: param.address),
                    kAudioUnitScope_Global,
                    0,
                    &live
                )
                if status == noErr && live.isFinite {
                    value = live
                }
            }
            guard value.isFinite else { continue }
            values[String(param.address)] = value
        }
        return values.isEmpty ? nil : values
    }

    /// Vero se TUTTI i parametri salvati coincidono con i valori vivi del plugin.
    /// Costa solo qualche AudioUnitGetParameter (<1 ms), molto meno di un
    /// ripristino ClassInfo su plugin Waves.
    private func liveParametersMatch(_ saved: [String: Float]?, on audioUnit: AVAudioUnit) -> Bool {
        guard let saved = saved, !saved.isEmpty,
              let live = captureParameterValues(for: audioUnit) else {
            return false
        }
        for (key, savedValue) in saved {
            guard let liveValue = live[key] else { return false }
            let tolerance = max(1e-4, abs(savedValue) * 1e-4)
            if abs(liveValue - savedValue) > tolerance {
                return false
            }
        }
        return true
    }

    /// Vero se gli indirizzi del parameterTree coincidono con gli ID AUv2 in
    /// scope globale (caso tipico dei plugin v2 bridgiati): solo allora
    /// AudioUnitGetParameter(address) legge lo stesso parametro.
    private static func isGlobalScopeV2Tree(_ tree: AUParameterTree) -> Bool {
        return tree.allParameters.allSatisfy { $0.address <= AUParameterAddress(UInt32.max) }
    }

    private func applyParameterValues(_ values: [String: Float]?, to audioUnit: AVAudioUnit) {
        guard let values = values, !values.isEmpty,
              let tree = audioUnit.auAudioUnit.parameterTree else {
            return
        }
        for param in tree.allParameters where param.flags.contains(.flag_IsWritable) {
            guard let saved = values[String(param.address)], saved.isFinite else { continue }
            var target = saved
            if param.minValue <= param.maxValue {
                target = min(max(saved, param.minValue), param.maxValue)
            }
            param.setValue(target, originator: nil)
        }
    }

    /// Avvisa host/GUI del plugin che tutti i parametri sono cambiati dopo un ripristino stato.
    private func notifyAllParametersChanged(for audioUnit: AVAudioUnit) {
        var anyParameter = AudioUnitParameter(
            mAudioUnit: audioUnit.audioUnit,
            mParameterID: AudioUnitParameterID(kAUParameterListener_AnyParameter),
            mScope: kAudioUnitScope_Global,
            mElement: 0
        )
        _ = AUParameterListenerNotify(nil, nil, &anyParameter)
    }

    private func parseNumericDisplayValue(from text: String) -> Float? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var token = ""
        var started = false
        for ch in trimmed {
            if ch.isNumber || ch == "." || ch == "," || (ch == "-" && !started) {
                token.append(ch == "," ? "." : ch)
                started = true
            } else if started {
                break
            }
        }
        guard !token.isEmpty, let val = Float(token), val.isFinite else {
            return nil
        }
        return val
    }

    private func resolveParameterValue(
        _ param: AUParameter,
        targetDisplayValue: Float
    ) -> Float {
        let minVal = param.minValue
        let maxVal = param.maxValue
        guard maxVal > minVal else { return minVal }

        if targetDisplayValue >= minVal && targetDisplayValue <= maxVal {
            let text = formattedDisplayValue(for: param, at: targetDisplayValue)
            if let parsed = parseNumericDisplayValue(from: text),
               abs(parsed - targetDisplayValue) <= max(0.05, abs(targetDisplayValue) * 0.05) {
                return targetDisplayValue
            }
        }

        let minText = formattedDisplayValue(for: param, at: minVal)
        let maxText = formattedDisplayValue(for: param, at: maxVal)
        let span = maxVal - minVal

        var loVal = minVal
        var loDisp = parseNumericDisplayValue(from: minText)
        if loDisp == nil {
            for frac in [Float(0.005), 0.01, 0.02, 0.05, 0.1, 0.25, 0.5] {
                let probe = minVal + frac * span
                if let parsed = parseNumericDisplayValue(from: formattedDisplayValue(for: param, at: probe)) {
                    loVal = probe
                    loDisp = parsed
                    break
                }
            }
        }

        var hiVal = maxVal
        var hiDisp = parseNumericDisplayValue(from: maxText)
        if hiDisp == nil {
            for frac in [Float(0.995), 0.99, 0.98, 0.95, 0.9, 0.75, 0.5] {
                let probe = minVal + frac * span
                if let parsed = parseNumericDisplayValue(from: formattedDisplayValue(for: param, at: probe)) {
                    hiVal = probe
                    hiDisp = parsed
                    break
                }
            }
        }

        if let minDisp = loDisp,
           let maxDisp = hiDisp,
           maxDisp != minDisp {
            let lowDisp = min(minDisp, maxDisp)
            let highDisp = max(minDisp, maxDisp)

            if highDisp <= 1.05 && lowDisp >= 0.0 && targetDisplayValue > 1.0 && targetDisplayValue <= 100.0 {
                return minVal + (targetDisplayValue / 100.0) * span
            }

            if targetDisplayValue >= lowDisp - 0.05 && targetDisplayValue <= highDisp + 0.05 {
                let ascending = maxDisp > minDisp
                var lo = loVal
                var hi = hiVal
                for _ in 0..<24 {
                    let mid = 0.5 * (lo + hi)
                    let midText = formattedDisplayValue(for: param, at: mid)
                    guard let midDisp = parseNumericDisplayValue(from: midText) else {
                        break
                    }
                    if (ascending && midDisp < targetDisplayValue) || (!ascending && midDisp > targetDisplayValue) {
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                return 0.5 * (lo + hi)
            }
        }

        return min(maxVal, max(minVal, targetDisplayValue))
    }

    private func applyMetaFlangerCustomDefaults(to plugin: AVAudioUnit) {
        guard let tree = plugin.auAudioUnit.parameterTree else { return }

        for param in tree.allParameters {
            let name = param.displayName.lowercased()
            let ident = param.identifier.lowercased()
            let combined = "\(name) \(ident)"
            guard !combined.contains("bypass") else { continue }

            if combined.contains("mix") {
                param.setValue(resolveParameterValue(param, targetDisplayValue: 60.0), originator: nil)
            } else if (name == "gain" || ident == "gain" || name == "out" || ident == "out" || name == "output" || ident == "output" || combined.contains("out gain") || combined.contains("output gain") || combined.contains("out level") || combined.contains("output level")) && !combined.contains("input") && !combined.contains("feedback") && !combined.contains("delay") {
                param.setValue(resolveParameterValue(param, targetDisplayValue: -1.5), originator: nil)
            } else if combined.contains("stereo") && !combined.contains("mono") {
                param.setValue(resolveParameterValue(param, targetDisplayValue: 40.0), originator: nil)
            } else if combined.contains("depth") {
                param.setValue(resolveParameterValue(param, targetDisplayValue: 30.0), originator: nil)
            } else if name == "rate" || ident == "rate" || (combined.contains("rate") && !combined.contains("sync") && !combined.contains("sample")) {
                param.setValue(resolveParameterValue(param, targetDisplayValue: 0.20), originator: nil)
            } else if combined.contains("wave") {
                if let strings = param.valueStrings,
                   let idx = strings.firstIndex(where: { $0.lowercased().contains("sin") }) {
                    let count = max(1, strings.count - 1)
                    let span = param.maxValue - param.minValue
                    let target: Float = (span > 0 && abs(span - Float(count)) > 0.1)
                        ? (param.minValue + (Float(idx) / Float(count)) * span)
                        : (param.minValue + Float(idx))
                    param.setValue(target, originator: nil)
                } else {
                    let minInt = Int(param.minValue.rounded(.down))
                    let maxInt = Int(param.maxValue.rounded(.up))
                    if maxInt >= minInt && (maxInt - minInt) <= 16 {
                        for candidate in minInt...maxInt {
                            let label = formattedDisplayValue(for: param, at: Float(candidate)).lowercased()
                            if label.contains("sin") {
                                param.setValue(Float(candidate), originator: nil)
                                break
                            }
                        }
                    }
                }
            }
        }
    }

    private func applyJ37CustomDefaults(to plugin: AVAudioUnit) {
        guard let tree = plugin.auAudioUnit.parameterTree else { return }

        let containsToken3: (String) -> Bool = { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "3" { return true }
            let tokens = trimmed.components(separatedBy: CharacterSet.alphanumerics.inverted)
            return tokens.contains("3")
        }

        for param in tree.allParameters {
            let name = param.displayName.lowercased()
            let ident = param.identifier.lowercased()
            let combined = "\(name) \(ident)"
            guard !combined.contains("bypass") else { continue }

            let isDelayLevel = (combined.contains("delay") || combined.contains("echo"))
                && (combined.contains("level") || combined.contains("lvl") || combined.contains("gain"))
                && !combined.contains("feedback")
                && !combined.contains("fdbk")
                && !combined.contains("fbk")
                && !combined.contains("time")
                && !combined.contains("type")
                && !combined.contains("sync")
                && !combined.contains("hp")
                && !combined.contains("lp")
                && !combined.contains("filter")

            let isOutputLevel = (name == "output" || ident == "output" || name == "out" || ident == "out" || combined.contains("output level") || combined.contains("out level") || combined.contains("output gain") || combined.contains("out gain"))
                && !combined.contains("input")
                && !combined.contains("delay")
                && !combined.contains("echo")

            let isModeledTracks = (combined.contains("modeled") && combined.contains("track"))
                || combined.contains("modeled tracks")
                || name == "tracks"
                || ident == "tracks"

            if isDelayLevel {
                param.setValue(resolveParameterValue(param, targetDisplayValue: 0.0), originator: nil)
            } else if isOutputLevel {
                param.setValue(resolveParameterValue(param, targetDisplayValue: 0.0), originator: nil)
            } else if isModeledTracks {
                var matchedValue: Float?
                if let strings = param.valueStrings, !strings.isEmpty,
                   let idx = strings.firstIndex(where: containsToken3) {
                    let count = max(1, strings.count - 1)
                    let span = param.maxValue - param.minValue
                    matchedValue = (span > 0 && abs(span - Float(count)) > 0.1)
                        ? (param.minValue + (Float(idx) / Float(count)) * span)
                        : (param.minValue + Float(idx))
                } else {
                    let minInt = Int(param.minValue.rounded(.down))
                    let maxInt = Int(param.maxValue.rounded(.up))
                    if maxInt >= minInt && (maxInt - minInt) <= 16 {
                        for candidate in minInt...maxInt {
                            let label = formattedDisplayValue(for: param, at: Float(candidate))
                            if containsToken3(label) {
                                matchedValue = Float(candidate)
                                break
                            }
                        }
                    }
                }
                param.setValue(matchedValue ?? param.maxValue, originator: nil)
            }
        }
    }

    private func applyL1UltramaximizerCustomDefaults(to plugin: AVAudioUnit) {
        guard let tree = plugin.auAudioUnit.parameterTree else { return }

        for param in tree.allParameters {
            let name = param.displayName.lowercased()
            let ident = param.identifier.lowercased()
            let combined = "\(name) \(ident)"
            guard !combined.contains("bypass") else { continue }

            if combined.contains("thresh") {
                param.setValue(resolveParameterValue(param, targetDisplayValue: -1.0), originator: nil)
                break
            }
        }
    }

    /// Allinea le proprietà AUX interne ai valori correnti del nodo built-in.
    /// Legge tutto in locale PRIMA di assegnare, perché ogni assegnazione
    /// rilancia applyAuxNParameters() che riscrive tutti i parametri sul nodo.
    private func pullBuiltInAuxParametersFromNode(_ node: AVAudioUnitEffect, aux: Int) {
        guard aux == 1 || aux == 2 else { return }
        if let delay = node as? AVAudioUnitDelay {
            let time = delay.delayTime
            let feedback = delay.feedback
            let lowPass = delay.lowPassCutoff
            let wetDry = delay.wetDryMix
            if aux == 1 {
                aux1DelayTime = time
                aux1DelayFeedback = feedback
                aux1DelayLowPass = lowPass
                aux1DelayWetDry = wetDry
            } else {
                aux2DelayTime = time
                aux2DelayFeedback = feedback
                aux2DelayLowPass = lowPass
                aux2DelayWetDry = wetDry
            }
        } else if let reverb = node as? AVAudioUnitReverb {
            let wetDry = reverb.wetDryMix
            if aux == 1 { aux1ReverbWetDry = wetDry } else { aux2ReverbWetDry = wetDry }
        } else if let distortion = node as? AVAudioUnitDistortion {
            let preGain = distortion.preGain
            let wetDry = distortion.wetDryMix
            if aux == 1 {
                aux1DistortionPreGain = preGain
                aux1DistortionWetDry = wetDry
            } else {
                aux2DistortionPreGain = preGain
                aux2DistortionWetDry = wetDry
            }
        }
    }

    private func captureBuiltInFXParameters(for node: AVAudioUnit?, aux: Int? = nil) -> [String: Float]? {
        if let delay = node as? AVAudioUnitDelay {
            if let aux = aux {
                let time = Float(aux == 1 ? aux1DelayTime : aux2DelayTime)
                let feedback = aux == 1 ? aux1DelayFeedback : aux2DelayFeedback
                let lowPass = aux == 1 ? aux1DelayLowPass : aux2DelayLowPass
                let wetDry = aux == 1 ? aux1DelayWetDry : aux2DelayWetDry
                return [
                    "delayTime": time,
                    "feedback": feedback,
                    "lowPassCutoff": lowPass,
                    "wetDryMix": wetDry
                ]
            }
            return [
                "delayTime": Float(delay.delayTime),
                "feedback": delay.feedback,
                "lowPassCutoff": delay.lowPassCutoff,
                "wetDryMix": delay.wetDryMix
            ]
        } else if let reverb = node as? AVAudioUnitReverb {
            let wetDry: Float = aux.map { $0 == 1 ? aux1ReverbWetDry : aux2ReverbWetDry } ?? reverb.wetDryMix
            return ["wetDryMix": wetDry]
        } else if let distortion = node as? AVAudioUnitDistortion {
            if let aux = aux {
                return [
                    "preGain": aux == 1 ? aux1DistortionPreGain : aux2DistortionPreGain,
                    "wetDryMix": aux == 1 ? aux1DistortionWetDry : aux2DistortionWetDry
                ]
            }
            return [
                "preGain": distortion.preGain,
                "wetDryMix": distortion.wetDryMix
            ]
        }
        return nil
    }

    private func applyBuiltInFXParameters(
        _ params: [String: Float]?,
        to node: AVAudioUnit,
        aux: Int? = nil
    ) {
        if let delay = node as? AVAudioUnitDelay {
            if let params = params {
                if let time = params["delayTime"] { delay.delayTime = Double(time) }
                if let fbk = params["feedback"] { delay.feedback = fbk }
                if let lpf = params["lowPassCutoff"] { delay.lowPassCutoff = lpf }
                if let wet = params["wetDryMix"] { delay.wetDryMix = wet }
            }
            if let aux = aux {
                syncAuxPublishedPropertiesFromNode(aux: aux)
            }
        } else if let reverb = node as? AVAudioUnitReverb {
            if let params = params, let wet = params["wetDryMix"] {
                reverb.wetDryMix = wet
            }
            if let aux = aux {
                syncAuxPublishedPropertiesFromNode(aux: aux)
            }
        } else if let distortion = node as? AVAudioUnitDistortion {
            if let params = params {
                if let preGain = params["preGain"] { distortion.preGain = preGain }
                if let wet = params["wetDryMix"] { distortion.wetDryMix = wet }
            }
            if let aux = aux {
                syncAuxPublishedPropertiesFromNode(aux: aux)
            }
        }
    }

    private func syncAuxPublishedPropertiesFromNode(aux: Int) {
        isApplyingLoadedAuxParameters = true
        defer { isApplyingLoadedAuxParameters = false }

        if aux == 1 {
            if let reverb = aux1FXNode as? AVAudioUnitReverb {
                aux1ReverbWetDry = reverb.wetDryMix
            } else if let delay = aux1FXNode as? AVAudioUnitDelay {
                aux1DelayTime = delay.delayTime
                aux1DelayFeedback = delay.feedback
                aux1DelayLowPass = delay.lowPassCutoff
                aux1DelayWetDry = delay.wetDryMix
            } else if let distortion = aux1FXNode as? AVAudioUnitDistortion {
                aux1DistortionPreGain = distortion.preGain
                aux1DistortionWetDry = distortion.wetDryMix
            }
        } else if aux == 2 {
            if let reverb = aux2FXNode as? AVAudioUnitReverb {
                aux2ReverbWetDry = reverb.wetDryMix
            } else if let delay = aux2FXNode as? AVAudioUnitDelay {
                aux2DelayTime = delay.delayTime
                aux2DelayFeedback = delay.feedback
                aux2DelayLowPass = delay.lowPassCutoff
                aux2DelayWetDry = delay.wetDryMix
            } else if let distortion = aux2FXNode as? AVAudioUnitDistortion {
                aux2DistortionPreGain = distortion.preGain
                aux2DistortionWetDry = distortion.wetDryMix
            }
        }
    }

    private func captureOptionalFXSlotConfiguration(
        node: AVAudioUnit?,
        pluginName: String?,
        fallbackBuiltInType: AuxEffectType = .reverb
    ) -> FXSlotConfiguration? {
        guard let node = node else { return nil }
        let desc = node.audioComponentDescription
        return FXSlotConfiguration(
            builtInEffectRawValue: fallbackBuiltInType.rawValue,
            pluginName: pluginName,
            componentDescription: AudioComponentDescriptorData(
                componentType: desc.componentType,
                componentSubType: desc.componentSubType,
                componentManufacturer: desc.componentManufacturer
            ),
            fullStateData: encodeFullState(for: node),
            builtInParameters: captureBuiltInFXParameters(for: node),
            parameterValues: captureParameterValues(for: node)
        )
    }

    private func captureFXSlotConfiguration(
        aux: Int,
        builtInType: AuxEffectType,
        builtInNode: AVAudioUnitEffect,
        customNode: AVAudioUnit?,
        pluginName: String?
    ) -> FXSlotConfiguration {
        if let customNode = customNode {
            let desc = customNode.audioComponentDescription
            return FXSlotConfiguration(
                builtInEffectRawValue: builtInType.rawValue,
                pluginName: pluginName,
                componentDescription: AudioComponentDescriptorData(
                    componentType: desc.componentType,
                    componentSubType: desc.componentSubType,
                    componentManufacturer: desc.componentManufacturer
                ),
                fullStateData: encodeFullState(for: customNode),
                builtInParameters: nil,
                parameterValues: captureParameterValues(for: customNode)
            )
        } else {
            // Prima si leggono i valori VERI del nodo (possono essere stati
            // cambiati dalla GUI del plugin), poi si salvano. Prima veniva
            // chiamato configureAuxEffectNode, che riscriveva sul nodo i valori
            // interni (es. delay 254 ms / feedback 60) cancellando le modifiche
            // fatte dalla GUI: in Live-Set il delay tornava diverso dal salvato.
            pullBuiltInAuxParametersFromNode(builtInNode, aux: aux)
            return FXSlotConfiguration(
                builtInEffectRawValue: builtInType.rawValue,
                pluginName: nil,
                componentDescription: nil,
                fullStateData: encodeFullState(for: builtInNode),
                builtInParameters: captureBuiltInFXParameters(for: builtInNode, aux: aux)
            )
        }
    }

    private func descriptorMatches(
        _ node: AVAudioUnit,
        _ saved: AudioComponentDescriptorData
    ) -> Bool {
        let desc = node.audioComponentDescription
        return desc.componentType == saved.componentType &&
            desc.componentSubType == saved.componentSubType &&
            desc.componentManufacturer == saved.componentManufacturer
    }

    private struct InstantiatedPluginCandidate {
        let audioUnit: AVAudioUnit?
        let pluginName: String
        let inputFormat: AVAudioFormat?
        let outputFormat: AVAudioFormat?
        let errorMessage: String?
    }

    private enum ResolvedFXSlotPlan {
        case noChange
        case clearToNone(error: String?)
        case keepExistingAndApplyState(Data?, builtInParameters: [String: Float]?, parameterValues: [String: Float]?)
        case applyBuiltIn(type: AuxEffectType, stateData: Data?, builtInParameters: [String: Float]?, parameterValues: [String: Float]?)
        case applyCustomPlugin(
            plugin: AVAudioUnit,
            name: String,
            inputFormat: AVAudioFormat,
            outputFormat: AVAudioFormat,
            stateData: Data?,
            builtInParameters: [String: Float]?,
            parameterValues: [String: Float]?
        )
        case failedPluginFallback(
            error: String,
            fallbackType: AuxEffectType
        )

        var requiresGraphRebuild: Bool {
            switch self {
            case .noChange, .keepExistingAndApplyState:
                return false
            case .clearToNone, .applyBuiltIn, .applyCustomPlugin, .failedPluginFallback:
                return true
            }
        }

        var requiresStateMutation: Bool {
            switch self {
            case .noChange:
                return false
            case .clearToNone, .keepExistingAndApplyState, .applyBuiltIn, .applyCustomPlugin, .failedPluginFallback:
                return true
            }
        }
    }

    private func beginPluginLoadIfNeeded(
        config: FXSlotConfiguration?,
        currentCustomNode: AVAudioUnit?,
        engineSampleRate: Double,
        group: DispatchGroup,
        completion: @escaping (InstantiatedPluginCandidate?) -> Void
    ) {
        guard let config = config,
              let descData = config.componentDescription else {
            completion(nil)
            return
        }

        if let existing = currentCustomNode,
           descriptorMatches(existing, descData) {
            completion(nil)
            return
        }

        let desc = AudioComponentDescription(
            componentType: descData.componentType,
            componentSubType: descData.componentSubType,
            componentManufacturer: descData.componentManufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        let matched = AVAudioUnitComponentManager.shared().components(matching: desc)
        let resolvedName = config.pluginName ?? matched.first?.name ?? "AU Plugin"

        guard !matched.isEmpty else {
            completion(
                InstantiatedPluginCandidate(
                    audioUnit: nil,
                    pluginName: resolvedName,
                    inputFormat: nil,
                    outputFormat: nil,
                    errorMessage: "Plugin '\(resolvedName)' non trovato su questo Mac."
                )
            )
            return
        }

        group.enter()
        AVAudioUnit.instantiate(with: desc, options: []) { [weak self] audioUnit, error in
            if let error = error {
                completion(
                    InstantiatedPluginCandidate(
                        audioUnit: nil,
                        pluginName: resolvedName,
                        inputFormat: nil,
                        outputFormat: nil,
                        errorMessage: error.localizedDescription
                    )
                )
            } else if let audioUnit = audioUnit, let self = self {
                switch self.negotiatePluginFormats(for: audioUnit, engineSampleRate: engineSampleRate) {
                case .valid(let inFmt, let outFmt):
                    completion(
                        InstantiatedPluginCandidate(
                            audioUnit: audioUnit,
                            pluginName: resolvedName,
                            inputFormat: inFmt,
                            outputFormat: outFmt,
                            errorMessage: nil
                        )
                    )
                case .invalid(let reason):
                    completion(
                        InstantiatedPluginCandidate(
                            audioUnit: nil,
                            pluginName: resolvedName,
                            inputFormat: nil,
                            outputFormat: nil,
                            errorMessage: reason
                        )
                    )
                }
            } else {
                completion(
                    InstantiatedPluginCandidate(
                        audioUnit: nil,
                        pluginName: resolvedName,
                        inputFormat: nil,
                        outputFormat: nil,
                        errorMessage: "Impossibile istanziare '\(resolvedName)'."
                    )
                )
            }
            group.leave()
        }
    }

    private func resolveSlotPlan(
        config: FXSlotConfiguration?,
        currentBuiltInType: AuxEffectType,
        currentCustomNode: AVAudioUnit?,
        candidate: InstantiatedPluginCandidate?
    ) -> ResolvedFXSlotPlan {
        guard let config = config else {
            return .noChange
        }

        let fallbackType = AuxEffectType(rawValue: config.builtInEffectRawValue) ?? currentBuiltInType

        if let descData = config.componentDescription {
            if let existing = currentCustomNode,
               descriptorMatches(existing, descData) {
                return .keepExistingAndApplyState(
                    config.fullStateData,
                    builtInParameters: config.builtInParameters,
                    parameterValues: config.parameterValues
                )
            }

            if let candidate = candidate {
                if let errorMsg = candidate.errorMessage {
                    return .failedPluginFallback(
                        error: errorMsg,
                        fallbackType: fallbackType
                    )
                }

                if let audioUnit = candidate.audioUnit,
                   let inFmt = candidate.inputFormat,
                   let outFmt = candidate.outputFormat {
                    return .applyCustomPlugin(
                        plugin: audioUnit,
                        name: candidate.pluginName,
                        inputFormat: inFmt,
                        outputFormat: outFmt,
                        stateData: config.fullStateData,
                        builtInParameters: config.builtInParameters,
                        parameterValues: config.parameterValues
                    )
                }
            }

            return .failedPluginFallback(
                error: "Plugin salvato non disponibile.",
                fallbackType: fallbackType
            )
        } else {
            if currentCustomNode == nil && currentBuiltInType == fallbackType {
                return .keepExistingAndApplyState(
                    config.fullStateData,
                    builtInParameters: config.builtInParameters,
                    parameterValues: config.parameterValues
                )
            }
            return .applyBuiltIn(
                type: fallbackType,
                stateData: config.fullStateData,
                builtInParameters: config.builtInParameters,
                parameterValues: config.parameterValues
            )
        }
    }

    private func resolveOptionalSlotPlan(
        config: FXSlotConfiguration?,
        currentNode: AVAudioUnit?,
        shouldClearWhenNil: Bool,
        candidate: InstantiatedPluginCandidate?
    ) -> ResolvedFXSlotPlan {
        guard let config = config else {
            if shouldClearWhenNil && currentNode != nil {
                return .clearToNone(error: nil)
            }
            return .noChange
        }

        if let descData = config.componentDescription {
            if let existing = currentNode,
               descriptorMatches(existing, descData) {
                return .keepExistingAndApplyState(
                    config.fullStateData,
                    builtInParameters: config.builtInParameters,
                    parameterValues: config.parameterValues
                )
            }

            if let candidate = candidate {
                if let errorMsg = candidate.errorMessage {
                    return .clearToNone(error: errorMsg)
                }

                if let audioUnit = candidate.audioUnit,
                   let inFmt = candidate.inputFormat,
                   let outFmt = candidate.outputFormat {
                    return .applyCustomPlugin(
                        plugin: audioUnit,
                        name: candidate.pluginName,
                        inputFormat: inFmt,
                        outputFormat: outFmt,
                        stateData: config.fullStateData,
                        builtInParameters: config.builtInParameters,
                        parameterValues: config.parameterValues
                    )
                }
            }

            return .clearToNone(error: "Plugin salvato non disponibile.")
        } else {
            let builtInType = AuxEffectType(rawValue: config.builtInEffectRawValue) ?? .reverb
            let builtInNode = makeAuxEffectNode(for: builtInType, aux: 0, reverbPreset: .largeHall)
            let inFmt = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
            let outFmt = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))
            return .applyCustomPlugin(
                plugin: builtInNode,
                name: builtInType.defaultDisplayName,
                inputFormat: inFmt,
                outputFormat: outFmt,
                stateData: config.fullStateData,
                builtInParameters: config.builtInParameters,
                parameterValues: config.parameterValues
            )
        }
    }

    // MARK: - Default PAD FX (Settings)

    /// Slot dei Default PAD FX impostabili da Settings.
    enum DefaultPadFXTarget: Equatable {
        /// "Default Pad FX": CH1-6 (stem).
        case allStems
        /// "Default Pad FX Channel N" (0-based): ha la precedenza su `allStems`.
        case channel(Int)
        /// "Default AUX 1/2": usati all'avvio e nei pack senza AUX salvati.
        case aux1
        case aux2
    }

    /// Pack da cui, solo la prima volta (file di default assente), viene
    /// copiato il Default Pad FX di CH2.
    static let defaultInsertSourcePackName = "Beat It"

    private struct PersistedDefaultInsertFX: Codable {
        var allStems: FXSlotConfiguration?
        /// Chiave = indice canale (0-based) come stringa.
        var channels: [String: FXSlotConfiguration]?
        var aux1: FXSlotConfiguration? = nil
        var aux2: FXSlotConfiguration? = nil
    }

    private var defaultPadFXAllStems: FXSlotConfiguration?
    private var defaultPadFXByChannel: [Int: FXSlotConfiguration] = [:]
    /// nil = effetto di fabbrica (`defaultAux1Config` / `defaultAux2Config`).
    private var defaultAux1FX: FXSlotConfiguration?
    private var defaultAux2FX: FXSlotConfiguration?
    private var isDefaultPadFXLoaded = false

    /// Nomi mostrati in Settings (nil = nessun effetto).
    @Published private(set) var defaultPadFXName: String? = nil
    @Published private(set) var defaultPadFXCH2Name: String? = nil
    /// Nomi dei default AUX scelti in Settings (nil = di fabbrica).
    @Published private(set) var defaultAux1FXName: String? = nil
    @Published private(set) var defaultAux2FXName: String? = nil
    static let factoryAux1Name = defaultAux1Config.pluginName ?? "AUX 1"
    static let factoryAux2Name = defaultAux2Config.pluginName ?? "AUX 2"

    private static var persistedDefaultInsertFXURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base
            .appendingPathComponent("LiveStemPlayer", isDirectory: true)
            .appendingPathComponent("default_pad_fx.json")
    }

    private static func normalizedPackKey(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func displayName(for config: FXSlotConfiguration?) -> String? {
        guard let config = config else { return nil }
        if let name = config.pluginName, !name.isEmpty { return name }
        return AuxEffectType(rawValue: config.builtInEffectRawValue)?.defaultDisplayName ?? "Plugin"
    }

    private func refreshDefaultPadFXNames() {
        defaultPadFXName = Self.displayName(for: defaultPadFXAllStems)
        defaultPadFXCH2Name = Self.displayName(for: defaultPadFXByChannel[1])
        defaultAux1FXName = Self.displayName(for: defaultAux1FX)
        defaultAux2FXName = Self.displayName(for: defaultAux2FX)
    }

    /// Default PAD FX per un canale: prima quello specifico del canale, poi quello generale (CH1-6).
    private func defaultPadFX(forChannel index: Int) -> FXSlotConfiguration? {
        if let specific = defaultPadFXByChannel[index] { return specific }
        return index < 6 ? defaultPadFXAllStems : nil
    }

    /// Carica i Default PAD FX da disco. Se il file non esiste ancora, il
    /// Default Pad FX Channel 2 viene copiato una volta dal PAD FX di CH2 di
    /// "Beat It" (copia fissa: cambiare Beat It dopo non cambia il default).
    private func ensureDefaultPadFXLoaded() {
        guard !isDefaultPadFXLoaded, let url = Self.persistedDefaultInsertFXURL else { return }

        if let data = try? Data(contentsOf: url) {
            if let decoded = try? JSONDecoder().decode(PersistedDefaultInsertFX.self, from: data) {
                defaultPadFXAllStems = decoded.allStems
                var byChannel: [Int: FXSlotConfiguration] = [:]
                for (key, config) in decoded.channels ?? [:] {
                    if let idx = Int(key) { byChannel[idx] = config }
                }
                defaultPadFXByChannel = byChannel
                defaultAux1FX = decoded.aux1
                defaultAux2FX = decoded.aux2
            } else {
                print("[DEFAULT PAD FX WARN] default_pad_fx.json non leggibile: nessun default.")
            }
            isDefaultPadFXLoaded = true
            refreshDefaultPadFXNames()
            return
        }

        // Primo avvio: serve la lista pack per trovare "Beat It".
        guard !availablePacks.isEmpty else { return }
        isDefaultPadFXLoaded = true

        let key = Self.normalizedPackKey(Self.defaultInsertSourcePackName)
        if let source = availablePacks.first(where: {
            Self.normalizedPackKey($0.metadata.packName) == key ||
            Self.normalizedPackKey($0.folderURL.lastPathComponent) == key
        }) {
            let ch2: FXSlotConfiguration?
            if let inserts = source.metadata.channelInsertFX {
                ch2 = inserts.count > 1 ? inserts[1] : nil
            } else {
                ch2 = source.metadata.padFX
            }
            if let ch2 = ch2 {
                defaultPadFXByChannel[1] = ch2
                print("[DEFAULT PAD FX] Default Pad FX Channel 2 copiato da '\(source.metadata.packName)'.")
            }
        }
        persistDefaultPadFX()
    }

    private func persistDefaultPadFX() {
        refreshDefaultPadFXNames()
        guard let url = Self.persistedDefaultInsertFXURL else { return }
        let payload = PersistedDefaultInsertFX(
            allStems: defaultPadFXAllStems,
            channels: Dictionary(uniqueKeysWithValues: defaultPadFXByChannel.map { (String($0.key), $0.value) }),
            aux1: defaultAux1FX,
            aux2: defaultAux2FX
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(payload).write(to: url, options: .atomic)
        } catch {
            print("[DEFAULT PAD FX WARN] Impossibile salvare \(url.path): \(error.localizedDescription)")
        }
    }

    private func setDefaultPadFX(_ config: FXSlotConfiguration?, for target: DefaultPadFXTarget) {
        ensureDefaultPadFXLoaded()
        isDefaultPadFXLoaded = true
        switch target {
        case .allStems:
            defaultPadFXAllStems = config
        case .channel(let index):
            defaultPadFXByChannel[index] = config
        case .aux1:
            defaultAux1FX = config
        case .aux2:
            defaultAux2FX = config
        }
        persistDefaultPadFX()
    }

    /// Imposta come default un effetto built-in (parametri di fabbrica).
    func setDefaultPadFXBuiltIn(_ type: AuxEffectType, for target: DefaultPadFXTarget) {
        if target == .aux1 || target == .aux2 {
            // Gli AUX tengono i built-in nel loro nodo, senza plugin.
            setDefaultPadFX(
                FXSlotConfiguration(
                    builtInEffectRawValue: type.rawValue,
                    pluginName: nil,
                    componentDescription: nil,
                    fullStateData: nil
                ),
                for: target
            )
            return
        }
        let node = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
        let config = captureOptionalFXSlotConfiguration(
            node: node,
            pluginName: type.defaultDisplayName,
            fallbackBuiltInType: type
        )
        setDefaultPadFX(config, for: target)
    }

    /// Imposta come default un plugin AU (stato di default del plugin).
    func setDefaultPadFXPlugin(_ component: AVAudioUnitComponent, for target: DefaultPadFXTarget) {
        let desc = component.audioComponentDescription
        let descData = AudioComponentDescriptorData(
            componentType: desc.componentType,
            componentSubType: desc.componentSubType,
            componentManufacturer: desc.componentManufacturer
        )
        // Scegliere il plugin di fabbrica di un AUX equivale a ripristinarlo.
        if (target == .aux1 && Self.defaultAux1Config.componentDescription == descData) ||
            (target == .aux2 && Self.defaultAux2Config.componentDescription == descData) {
            setDefaultPadFX(nil, for: target)
            return
        }
        let isDefaultPadPlugin = Self.defaultPadConfig.componentDescription == descData
        let config = FXSlotConfiguration(
            builtInEffectRawValue: AuxEffectType.reverb.rawValue,
            pluginName: component.name,
            componentDescription: descData,
            fullStateData: isDefaultPadPlugin ? Self.defaultPadConfig.fullStateData : nil
        )
        setDefaultPadFX(config, for: target)
    }

    /// Copia come default il PAD FX attualmente caricato su un canale
    /// (plugin + stato + parametri, così come è regolato ora).
    func setDefaultPadFXFromChannel(_ channelIndex: Int, for target: DefaultPadFXTarget) {
        guard channelIndex >= 0 && channelIndex < channels.count else { return }
        let channel = channels[channelIndex]
        guard let config = captureOptionalFXSlotConfiguration(
            node: channel.insertFXNode,
            pluginName: channel.insertPluginName
        ) else {
            insertCleanupIsError = true
            insertCleanupStatusMessage = "CH\(channelIndex + 1) non ha un PAD FX caricato da copiare."
            return
        }
        setDefaultPadFX(config, for: target)
        insertCleanupIsError = false
        insertCleanupStatusMessage = "Default impostato da CH\(channelIndex + 1): '\(Self.displayName(for: config) ?? "")'."
    }

    /// Copia come default l'effetto AUX caricato ora, così com'è regolato.
    func setDefaultAuxFXFromCurrent(_ target: DefaultPadFXTarget) {
        let config: FXSlotConfiguration
        switch target {
        case .aux1:
            config = captureFXSlotConfiguration(
                aux: 1,
                builtInType: aux1EffectType,
                builtInNode: aux1FXNode,
                customNode: aux1CustomFXNode,
                pluginName: aux1PluginName
            )
        case .aux2:
            config = captureFXSlotConfiguration(
                aux: 2,
                builtInType: aux2EffectType,
                builtInNode: aux2FXNode,
                customNode: aux2CustomFXNode,
                pluginName: aux2PluginName
            )
        case .allStems, .channel:
            return
        }
        setDefaultPadFX(config, for: target)
        insertCleanupIsError = false
        insertCleanupStatusMessage = "Default \(target == .aux1 ? "AUX 1" : "AUX 2") impostato: '\(Self.displayName(for: config) ?? "")'."
    }

    func clearDefaultPadFX(for target: DefaultPadFXTarget) {
        setDefaultPadFX(nil, for: target)
    }

    /// Scrive nel metadata.json del pack i PAD FX di default appena applicati,
    /// così il pack non è più "nuovo": da qui in poi vale solo quello salvato
    /// (se l'effetto viene rimosso, il brano resta senza effetto).
    private func persistDefaultInsertsToNewPack(
        folderURL: URL,
        baseMetadata: StemPackMetadata,
        inserts: [FXSlotConfiguration?]
    ) {
        var metadata = baseMetadata
        metadata.padFX = nil
        metadata.channelInsertFX = inserts
        let metaURL = folderURL.appendingPathComponent("metadata.json")
        if let idx = availablePacks.firstIndex(where: { $0.folderURL == folderURL }) {
            availablePacks[idx].metadata = metadata
        }
        DispatchQueue.global(qos: .utility).async {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(metadata).write(to: metaURL, options: .atomic)
            } catch {
                print("[DEFAULT PAD FX WARN] Errore scrittura \(metaURL.path): \(error.localizedDescription)")
            }
        }
    }

    func loadHighlightedPack(autoPlay: Bool = false) {
        loadStemPack(
            at: highlightedPackIndex,
            autoPlay: autoPlay
        )
    }

    func loadStemPack(
        at packIndex: Int,
        autoPlay: Bool = false
    ) {
        guard setlistPacks.indices.contains(packIndex) else { return }
        loadStemPack(setlistPacks[packIndex], autoPlay: autoPlay)
    }

    /// Carica un pack anche se non e' nella scaletta attiva.
    private func loadStemPack(
        _ pack: StemPackItem,
        autoPlay: Bool = false
    ) {
        PerfLogger.shared.pushContext("loadStemPack: \(pack.metadata.packName)")
        defer { PerfLogger.shared.popContext() }

        let fm = FileManager.default

        stopAll()
        packSaveMessage = nil
        packSaveIsError = false

        let allowedExt: Set<String> = [
            "wav", "aif", "aiff", "mp3", "m4a", "flac"
        ]

        let allFiles = (try? fm.contentsOfDirectory(
            at: pack.folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let audioFiles = allFiles
            .filter {
                allowedExt.contains($0.pathExtension.lowercased())
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare(
                    $1.lastPathComponent
                ) == .orderedAscending
            }

        let stemChannelCount = min(6, channels.count)
        var originalTargetURLs = [URL?](repeating: nil, count: stemChannelCount)

        for i in 0..<stemChannelCount {
            let explicitStem = audioFiles.first {
                $0.deletingPathExtension()
                    .lastPathComponent.lowercased() == "stem\(i + 1)"
            }

            originalTargetURLs[i] = explicitStem ??
                (i < audioFiles.count ? audioFiles[i] : nil)
        }

        let activeModeAtStart = operatingMode
        var effectiveURLs = [URL?](repeating: nil, count: stemChannelCount)
        var isFrozenFlags = [Bool](repeating: false, count: stemChannelCount)

        let savedPreInserts = pack.metadata.channelPreInsertFX
        let savedChannelSettings = pack.metadata.channelSettings

        for i in 0..<stemChannelCount {
            guard let origURL = originalTargetURLs[i] else { continue }
            let savedPreConfig = (savedPreInserts != nil && i < savedPreInserts!.count) ? savedPreInserts![i] : nil
            let savedPreActive = (i < savedChannelSettings.count) ? (savedChannelSettings[i].isPreInsertActive ?? true) : true
            let hasFrozenPreInsert = savedPreActive && savedPreConfig != nil
            let hasFrozenEQ = (i < savedChannelSettings.count) ? (Self.makeFrozenEQSignature(from: savedChannelSettings[i]) != nil) : false
            if activeModeAtStart == .liveSet && (hasFrozenPreInsert || hasFrozenEQ) {
                let frozenURL = Self.frozenFileURL(forOriginalURL: origURL, packFolderURL: pack.folderURL)
                if fm.fileExists(atPath: frozenURL.path) {
                    effectiveURLs[i] = frozenURL
                    isFrozenFlags[i] = true
                    continue
                }
            }
            effectiveURLs[i] = origURL
            isFrozenFlags[i] = false
        }

        let loadID = UUID()
        setCurrentPackLoadGeneration(loadID)

        if let index = setlistPacks.firstIndex(where: { $0.folderURL == pack.folderURL }) {
            highlightedPackIndex = index
        }
        loadedPackName = pack.metadata.packName
        loadedPackURL = pack.folderURL
        isPlaying = false
        isLoadingPack = true

        let group = DispatchGroup()
        let lock = NSLock()
        var decodedResults = [(file: AVAudioFile, buffer: AVAudioPCMBuffer)?](
            repeating: nil,
            count: stemChannelCount
        )

        let totalChannels = channels.count
        var targetPreInsertConfigs = [FXSlotConfiguration?](repeating: nil, count: totalChannels)
        if let savedPreInserts = savedPreInserts {
            for i in 0..<min(stemChannelCount, savedPreInserts.count) {
                let savedPreActive = (i < savedChannelSettings.count) ? (savedChannelSettings[i].isPreInsertActive ?? true) : true
                // In Live-Set su tracce con Pre-Insert freezato o in bypass, scarica il plugin da CPU/RAM.
                if activeModeAtStart == .liveSet && (isFrozenFlags[i] || !savedPreActive) {
                    targetPreInsertConfigs[i] = nil
                } else {
                    targetPreInsertConfigs[i] = savedPreInserts[i]
                }
            }
        }

        let savedInserts = pack.metadata.channelInsertFX
        let hasNewInsertSchema = (savedInserts != nil)

        var targetInsertConfigs = [FXSlotConfiguration?](repeating: nil, count: totalChannels)
        if let savedInserts = savedInserts {
            for i in 0..<min(totalChannels, savedInserts.count) {
                targetInsertConfigs[i] = savedInserts[i]
            }
        } else if let legacyPad = pack.metadata.padFX {
            for i in 0..<min(6, totalChannels) {
                targetInsertConfigs[i] = legacyPad
            }
        }

        // Default PAD FX (Settings): solo per un pack nuovo (importato o
        // caricato per la prima volta, cioè senza PAD FX mai salvati).
        // Viene subito scritto nel metadata.json: se poi l'effetto viene
        // rimosso, il brano resta senza.
        if savedInserts == nil && pack.metadata.padFX == nil {
            ensureDefaultPadFXLoaded()
            var applied = false
            for i in 0..<totalChannels where targetInsertConfigs[i] == nil {
                if let config = defaultPadFX(forChannel: i) {
                    targetInsertConfigs[i] = config
                    applied = true
                    print("[CH\(i + 1) INSERT] Pack nuovo: applico il Default Pad FX.")
                }
            }
            if applied {
                persistDefaultInsertsToNewPack(
                    folderURL: pack.folderURL,
                    baseMetadata: pack.metadata,
                    inserts: (0..<max(8, totalChannels)).map { $0 < totalChannels ? targetInsertConfigs[$0] : nil }
                )
            }
        }

        var preInsertCandidates = [InstantiatedPluginCandidate?](repeating: nil, count: totalChannels)
        var insertCandidates = [InstantiatedPluginCandidate?](repeating: nil, count: totalChannels)
        var masterCandidate: InstantiatedPluginCandidate?
        var aux1Candidate: InstantiatedPluginCandidate?
        var aux2Candidate: InstantiatedPluginCandidate?

        let decodeGroup = DispatchGroup()
        for i in 0..<stemChannelCount {
            guard let url = effectiveURLs[i] else { continue }
            let skipNorm = isFrozenFlags[i]
            if let reused = channels[i].reusableDecodedAudio(for: url) {
                decodedResults[i] = reused
                continue
            }
            decodeGroup.enter()
            packDecodeQueue.async { [weak self] in
                guard let self = self,
                      self.isCurrentPackLoadGeneration(loadID) else {
                    decodeGroup.leave()
                    return
                }
                self.packDecodeSemaphore.wait()
                defer { self.packDecodeSemaphore.signal() }
                guard self.isCurrentPackLoadGeneration(loadID) else {
                    decodeGroup.leave()
                    return
                }
                let decoded = AudioChannelStrip.decodeStereoBuffer(
                    from: url,
                    channelIndex: i,
                    skipNormalization: skipNorm
                )
                lock.lock()
                decodedResults[i] = decoded
                lock.unlock()
                decodeGroup.leave()
            }
        }

        let metaURL = pack.folderURL.appendingPathComponent("metadata.json")
        let hasVerifiedSavedBPM: Bool = {
            if pack.metadata.isBPMVerified == true && pack.metadata.bpm > 0 {
                return true
            }
            guard let data = try? Data(contentsOf: metaURL),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let savedBPM = dict["bpm"] as? Double,
                  savedBPM > 0 else {
                return false
            }
            if (dict["isBPMVerified"] as? Bool) == true {
                return true
            }
            return abs(savedBPM - 120.0) >= 0.05
        }()
        var detectedBPM: Double?

        group.enter()
        decodeGroup.notify(queue: packDecodeQueue) { [weak self] in
            defer { group.leave() }
            guard let self = self,
                  self.isCurrentPackLoadGeneration(loadID) else {
                return
            }
            if !hasVerifiedSavedBPM {
                lock.lock()
                let buffers = decodedResults.compactMap { $0?.buffer }
                lock.unlock()

                if let audioBPM = Self.detectBPMFromAudioBuffers(buffers) {
                    lock.lock()
                    detectedBPM = audioBPM
                    lock.unlock()
                } else if let metaFallback = Self.detectBPMForPack(folderURL: pack.folderURL, audioFiles: audioFiles) {
                    lock.lock()
                    detectedBPM = metaFallback
                    lock.unlock()
                }
            }
        }

        let engineSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate

        // Cambio di pack: AUX e ritorni CH7/CH8 restano quelli in uso.
        let keepsAuxInUse = hasAppliedFirstPack
        if keepsAuxInUse {
            for i in stemChannelCount..<totalChannels {
                targetInsertConfigs[i] = nil
            }
        }

        for i in 0..<stemChannelCount {
            beginPluginLoadIfNeeded(
                config: targetPreInsertConfigs[i],
                currentCustomNode: channels[i].preInsertFXNode,
                engineSampleRate: engineSampleRate,
                group: group
            ) { candidate in
                lock.lock()
                preInsertCandidates[i] = candidate
                lock.unlock()
            }
        }

        for i in 0..<totalChannels {
            beginPluginLoadIfNeeded(
                config: targetInsertConfigs[i],
                currentCustomNode: channels[i].insertFXNode,
                engineSampleRate: engineSampleRate,
                group: group
            ) { candidate in
                lock.lock()
                insertCandidates[i] = candidate
                lock.unlock()
            }
        }

        // Master FX costante per tutta la sessione: il pack non lo cambia
        // (anche se un metadata.json vecchio contiene ancora masterFX).
        beginPluginLoadIfNeeded(
            config: nil,
            currentCustomNode: masterFXNode,
            engineSampleRate: engineSampleRate,
            group: group
        ) { candidate in
            lock.lock()
            masterCandidate = candidate
            lock.unlock()
        }

        // AUX (solo al primo pack della sessione): quello salvato nel pack, poi il default di Settings, poi quello di fabbrica.
        ensureDefaultPadFXLoaded()
        let chosenAux1Config = pack.metadata.aux1FX ?? defaultAux1FX
        let chosenAux2Config = pack.metadata.aux2FX ?? defaultAux2FX
        let targetAux1Config = chosenAux1Config ?? Self.defaultAux1Config
        let targetAux2Config = chosenAux2Config ?? Self.defaultAux2Config

        beginPluginLoadIfNeeded(
            config: keepsAuxInUse ? nil : targetAux1Config,
            currentCustomNode: aux1CustomFXNode,
            engineSampleRate: engineSampleRate,
            group: group
        ) { candidate in
            lock.lock()
            aux1Candidate = candidate
            lock.unlock()
        }

        beginPluginLoadIfNeeded(
            config: keepsAuxInUse ? nil : targetAux2Config,
            currentCustomNode: aux2CustomFXNode,
            engineSampleRate: engineSampleRate,
            group: group
        ) { candidate in
            lock.lock()
            aux2Candidate = candidate
            lock.unlock()
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self,
                  self.packLoadGeneration == loadID else {
                return
            }

            PerfLogger.shared.withContext("loadStemPack.apply: \(pack.metadata.packName)") {
                let applyStart = HostTimeClock.nowTicks()
                self.isLoadingPack = false

                // 1. Ripristina Gain, EQ parametrico + filtri HP/LP, BPM e Track Shift per canale.
                let packBPM: Double
                if hasVerifiedSavedBPM && pack.metadata.bpm > 0 {
                    packBPM = pack.metadata.bpm
                } else if let detected = detectedBPM {
                    packBPM = detected
                    if let idx = self.availablePacks.firstIndex(where: { $0.folderURL == pack.folderURL }) {
                        self.availablePacks[idx].metadata.bpm = detected
                        self.availablePacks[idx].metadata.isBPMVerified = true
                    }
                    print("[STEMPACKS BPM] Calcolato BPM automatico per '\(pack.metadata.packName)': \(String(format: "%.2f", detected))")
                } else {
                    packBPM = pack.metadata.bpm > 0 ? pack.metadata.bpm : 120.0
                }
                self.bpmPersistWorkItem?.cancel()
                self.activePackBPM = packBPM
                self.bpmTapTimestamps.removeAll()
                self.lastControllerAux2TimeWriteTicks = 0
                self.lastControllerAux2FeedbackWriteTicks = 0

                self.isApplyingPackConfigurationState = true
                let savedChannels = pack.metadata.channelSettings
                for i in 0..<self.channels.count {
                    // Gain/EQ/PAD dei ritorni AUX: cambiarli altererebbe la coda.
                    if keepsAuxInUse && i >= stemChannelCount { continue }
                    let ch = self.channels[i]

                    if i < savedChannels.count {
                        let s = savedChannels[i]
                        if activeModeAtStart == .liveSet {
                            // In Live-Set l'EQ è già nel freeze: parte spento e flat, ma resta accendibile ed usabile live.
                            ch.resetStudioEQForLiveSetInitialState()
                        } else {
                            ch.isEQEnabled = s.isEQEnabled ?? true

                            // LF (30..450 Hz, -15..+15 dB, Shelf / Bell)
                            ch.lfFreqHz = Double(max(30.0, min(450.0, s.lowFreqHz ?? 100.0)))
                            ch.isLFBell = s.lfBell ?? false
                            ch.lfGainDB = max(-15.0, min(15.0, Double(s.lowGainDB)))

                            // LMF (200..2500 Hz, -15..+15 dB, Q 0.5..3.0) + fallback da vecchio Mid EQ
                            if let lmfGain = s.lmfGainDB {
                                ch.lmfGainDB = max(-15.0, min(15.0, Double(lmfGain)))
                                ch.lmfFreqHz = Double(max(200.0, min(2500.0, s.lmfFreqHz ?? 1000.0)))
                                ch.lmfQ = Double(max(0.5, min(3.0, s.lmfQ ?? 1.5)))
                            } else if abs(s.midGainDB) >= 0.01 && Double(s.midFreqHz ?? 1000.0) <= 1800.0 {
                                ch.lmfGainDB = max(-15.0, min(15.0, Double(s.midGainDB)))
                                ch.lmfFreqHz = Double(max(200.0, min(2500.0, s.midFreqHz ?? 1000.0)))
                                let legacyQ = AudioChannelStrip.qFactor(fromBandwidth: Double(s.midBandwidth ?? 1.0))
                                ch.lmfQ = max(0.5, min(3.0, legacyQ))
                            } else {
                                ch.lmfGainDB = 0.0
                                ch.lmfFreqHz = 1000.0
                                ch.lmfQ = 1.5
                            }

                            // HMF (600..7000 Hz, -15..+15 dB, Q 0.5..3.0) + fallback da vecchio Mid EQ se >1800 Hz
                            if let hmfGain = s.hmfGainDB {
                                ch.hmfGainDB = max(-15.0, min(15.0, Double(hmfGain)))
                                ch.hmfFreqHz = Double(max(600.0, min(7000.0, s.hmfFreqHz ?? 3000.0)))
                                ch.hmfQ = Double(max(0.5, min(3.0, s.hmfQ ?? 1.5)))
                            } else if abs(s.midGainDB) >= 0.01 && Double(s.midFreqHz ?? 1000.0) > 1800.0 {
                                ch.hmfGainDB = max(-15.0, min(15.0, Double(s.midGainDB)))
                                ch.hmfFreqHz = Double(max(600.0, min(7000.0, s.midFreqHz ?? 3000.0)))
                                let legacyQ = AudioChannelStrip.qFactor(fromBandwidth: Double(s.midBandwidth ?? 1.0))
                                ch.hmfQ = max(0.5, min(3.0, legacyQ))
                            } else {
                                ch.hmfGainDB = 0.0
                                ch.hmfFreqHz = 3000.0
                                ch.hmfQ = 1.5
                            }

                            // HF (1500..16000 Hz, -15..+15 dB, Shelf / Bell)
                            ch.hfFreqHz = Double(max(1500.0, min(16000.0, s.highFreqHz ?? 8000.0)))
                            ch.isHFBell = s.hfBell ?? false
                            ch.hfGainDB = max(-15.0, min(15.0, Double(s.highGainDB)))
                        }

                        if activeModeAtStart == .liveSet && i < 6 {
                            // Stem (CH1-6): in Live-Set il Gain parte da 0 dB (il Gain Prepare è nel freeze).
                            // CH7/CH8 (ritorni AUX) non sono freezati: ricaricano il Gain salvato in Prepare.
                            ch.gainValue = 0.0
                        } else {
                            ch.gainValue = max(-12.0, min(12.0, Double(s.gainDB)))
                        }
                        // Il pan non e' nel freeze: si ricarica uguale in Prepare e in Live-Set.
                        ch.panValue = max(-100.0, min(100.0, Double(s.pan ?? 0.0)))
                        ch.isPreInsertActive = s.isPreInsertActive ?? true
                        ch.configureTrackShift(beats: s.trackShiftBeats, bpm: packBPM)
                        if let insertActive = s.isInsertActive {
                            ch.isInsertActive = insertActive
                        }
                        // Mandate AUX1/AUX2 e filtro NON vengono dal pack: restano
                        // dove sono (= posizione reale delle manopole sul
                        // controller), come il mute. Eventuali aux1Send/aux2Send
                        // nei metadata.json vecchi vengono ignorati.
                    } else {
                        if activeModeAtStart == .liveSet {
                            ch.resetStudioEQForLiveSetInitialState()
                        } else {
                            ch.resetStudioEQToDefaults()
                        }
                        ch.gainValue = 0.0
                        ch.panValue = 0.0
                        ch.isPreInsertActive = true
                        ch.configureTrackShift(beats: 0, bpm: packBPM)
                    }
                }
                self.isApplyingPackConfigurationState = false

                // 2. Risolvi e applica configurazione FX (Pre-Insert + Insert Pad per canale + Master + AUX1/2).
                let fxStart = HostTimeClock.nowTicks()
                let preInsertPlans: [ResolvedFXSlotPlan] = (0..<self.channels.count).map { i in
                    guard i < stemChannelCount else { return .noChange }
                    return self.resolveOptionalSlotPlan(
                        config: targetPreInsertConfigs[i],
                        currentNode: self.channels[i].preInsertFXNode,
                        shouldClearWhenNil: true,
                        candidate: preInsertCandidates[i]
                    )
                }

                let insertPlans: [ResolvedFXSlotPlan] = (0..<self.channels.count).map { i in
                    self.resolveOptionalSlotPlan(
                        config: targetInsertConfigs[i],
                        currentNode: self.channels[i].insertFXNode,
                        shouldClearWhenNil: hasNewInsertSchema && !(keepsAuxInUse && i >= stemChannelCount),
                        candidate: insertCandidates[i]
                    )
                }

                let masterPlan = self.resolveOptionalSlotPlan(
                    config: nil,
                    currentNode: self.masterFXNode,
                    shouldClearWhenNil: false,
                    candidate: masterCandidate
                )

                let aux1Plan = self.resolveSlotPlan(
                    config: keepsAuxInUse ? nil : targetAux1Config,
                    currentBuiltInType: self.aux1EffectType,
                    currentCustomNode: self.aux1CustomFXNode,
                    candidate: aux1Candidate
                )

                let aux2Plan = self.resolveSlotPlan(
                    config: keepsAuxInUse ? nil : targetAux2Config,
                    currentBuiltInType: self.aux2EffectType,
                    currentCustomNode: self.aux2CustomFXNode,
                    candidate: aux2Candidate
                )

                for i in 0..<preInsertPlans.count {
                    if case .noChange = preInsertPlans[i] {} else {
                        self.pluginWindowManager.closeWindow(for: .channelPreInsert(i))
                        self.channels[i].preInsertLoadRequestID = UUID()
                    }
                }

                for i in 0..<insertPlans.count {
                    if case .noChange = insertPlans[i] {} else {
                        self.pluginWindowManager.closeWindow(for: .channelInsert(i))
                        self.channels[i].insertLoadRequestID = UUID()
                    }
                }

                if case .noChange = masterPlan {} else {
                    self.pluginWindowManager.closeWindow(for: .master)
                    self.masterPluginLoadRequestID = UUID()
                }

                if case .noChange = aux1Plan {} else {
                    self.pluginWindowManager.closeWindow(for: .aux1)
                    self.aux1PluginLoadRequestID = UUID()
                }

                if case .noChange = aux2Plan {} else {
                    self.pluginWindowManager.closeWindow(for: .aux2)
                    self.aux2PluginLoadRequestID = UUID()
                }

                let needsGraphRebuild =
                    preInsertPlans.contains(where: { $0.requiresGraphRebuild }) ||
                    insertPlans.contains(where: { $0.requiresGraphRebuild }) ||
                    masterPlan.requiresGraphRebuild ||
                    aux1Plan.requiresGraphRebuild ||
                    aux2Plan.requiresGraphRebuild

                let needsStateMutation =
                    preInsertPlans.contains(where: { $0.requiresStateMutation }) ||
                    insertPlans.contains(where: { $0.requiresStateMutation }) ||
                    masterPlan.requiresStateMutation ||
                    aux1Plan.requiresStateMutation ||
                    aux2Plan.requiresStateMutation

                var insertFxMs = 0.0
                var masterFxMs = 0.0
                var aux1FxMs = 0.0
                var aux2FxMs = 0.0

                // A motore acceso le code AUX continuano a suonare durante il cambio.
                let keepsEngineRunning = keepsAuxInUse && self.engine.isRunning

                let applyMutations = {
                    let t0 = HostTimeClock.nowTicks()
                    for i in 0..<preInsertPlans.count {
                        self.applyResolvedSlotPlan(preInsertPlans[i], slot: .channelPreInsert(i), engineKeepsRunning: keepsEngineRunning)
                    }
                    for i in 0..<insertPlans.count {
                        self.applyResolvedSlotPlan(insertPlans[i], slot: .channelInsert(i), engineKeepsRunning: keepsEngineRunning)
                    }
                    let t1 = HostTimeClock.nowTicks()
                    self.applyResolvedSlotPlan(masterPlan, slot: .master)
                    let t2 = HostTimeClock.nowTicks()
                    self.applyResolvedSlotPlan(aux1Plan, slot: .aux1)
                    let t3 = HostTimeClock.nowTicks()
                    self.applyResolvedSlotPlan(aux2Plan, slot: .aux2)
                    let t4 = HostTimeClock.nowTicks()

                    insertFxMs = HostTimeClock.milliseconds(from: t0, to: t1)
                    masterFxMs = HostTimeClock.milliseconds(from: t1, to: t2)
                    aux1FxMs = HostTimeClock.milliseconds(from: t2, to: t3)
                    aux2FxMs = HostTimeClock.milliseconds(from: t3, to: t4)
                }

                if keepsEngineRunning {
                    if self.isPlaying { self.stopAll() }
                    self.applyPackPluginsWithEngineRunning(
                        preInsertPlans: preInsertPlans,
                        insertPlans: insertPlans,
                        mutation: applyMutations
                    )
                } else if needsGraphRebuild {
                    self.performAudioGraphUpdate(resumeIfPlaying: false) {
                        applyMutations()
                    }
                } else if needsStateMutation {
                    self.isReconfiguringAudioGraph = true
                    self.engine.stop()
                    applyMutations()
                    self.isReconfiguringAudioGraph = false
                    self.startEngine()
                } else {
                    applyMutations()
                    self.startEngine()
                }
                self.hasAppliedFirstPack = true

                // A motore acceso i plugin rimasti al loro posto sono già a posto:
                // lo stato va riapplicato solo a quelli appena inseriti.
                let preInsertConfigsToReapply = targetPreInsertConfigs.enumerated().map { i, config -> FXSlotConfiguration? in
                    (keepsEngineRunning && !preInsertPlans[i].requiresGraphRebuild) ? nil : config
                }
                let insertConfigsToReapply = targetInsertConfigs.enumerated().map { i, config -> FXSlotConfiguration? in
                    (keepsEngineRunning && !insertPlans[i].requiresGraphRebuild) ? nil : config
                }
                // Alcuni plugin (es. compressori Pre-Insert) azzerano i parametri quando
                // l'engine li inizializza dopo l'attach: riapplica lo stato salvato a grafo pronto.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self = self,
                          self.packLoadGeneration == loadID else {
                        return
                    }
                    self.reapplySavedPluginStatesAfterPackLoad(
                        preInsertConfigs: preInsertConfigsToReapply,
                        insertConfigs: insertConfigsToReapply,
                        masterConfig: nil, // Master FX: impostazione di sessione
                        aux1Config: keepsAuxInUse ? nil : chosenAux1Config,
                        aux2Config: keepsAuxInUse ? nil : chosenAux2Config
                    )
                }
                if keepsAuxInUse {
                    // AUX2 invariato: niente da riallineare.
                } else if chosenAux2Config == nil {
                    if let aux2Node = self.aux2CustomFXNode,
                       let defaultDesc = Self.defaultAux2Config.componentDescription,
                       self.descriptorMatches(aux2Node, defaultDesc) {
                        self.applyJ37CustomDefaults(to: aux2Node)
                    }
                    self.applyDefaultDelayTempoToAux2()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        guard let self = self,
                              self.packLoadGeneration == loadID else {
                            return
                        }
                        self.syncChannel8KnobsFromAux2Parameters()
                    }
                }
                let fxTotalMs = HostTimeClock.milliseconds(from: fxStart)

                // 3. Installa i buffer audio decodificati.
                let audioStart = HostTimeClock.nowTicks()
                let packTrimSeconds = max(0.0, pack.metadata.leadingTrimSeconds ?? 0.0)
                self.originalStemURLsByChannel = originalTargetURLs
                for i in 0..<stemChannelCount {
                    let savedLoop = (i < savedChannels.count) ? savedChannels[i].isLooping : false
                    if let decoded = decodedResults[i] {
                        self.channels[i].installDecodedAudio(
                            file: decoded.file,
                            buffer: decoded.buffer,
                            loop: savedLoop,
                            autoPlay: false,
                            initialTrimSeconds: packTrimSeconds,
                            isFrozen: isFrozenFlags[i]
                        )
                    } else {
                        self.channels[i].clearAudio()
                    }
                }

                // CH7 e CH8 sono return FX, mai sorgenti audio.
                for i in stemChannelCount..<self.channels.count {
                    self.channels[i].clearAudio()
                }

                for i in 0..<stemChannelCount {
                    let savedPre = (savedPreInserts != nil && i < savedPreInserts!.count) ? savedPreInserts![i] : nil
                    self.lastFrozenPreInsertStates[i] = self.channels[i].preInsertFXNode.flatMap { self.encodeFullState(for: $0) } ?? savedPre?.fullStateData
                }
                if self.operatingMode == .prepare {
                    let currentPreConfigs: [FXSlotConfiguration?] = (0..<stemChannelCount).map { i in
                        self.captureOptionalFXSlotConfiguration(
                            node: self.channels[i].preInsertFXNode,
                            pluginName: self.channels[i].preInsertPluginName
                        )
                    }
                    let freezePlan = self.computeFreezePlan(folderURL: pack.folderURL, preInsertConfigs: currentPreConfigs)
                    self.hasUnfrozenPrepareChanges = !freezePlan.renderTasks.isEmpty || !freezePlan.staleFrozenURLs.isEmpty || freezePlan.manifestChanged
                } else {
                    self.hasUnfrozenPrepareChanges = false
                }

                self.activePackTrimSeconds = packTrimSeconds
                self.refreshHasLoadedStemState()
                let audioMs = HostTimeClock.milliseconds(from: audioStart)
                let totalApplyMs = HostTimeClock.milliseconds(from: applyStart)

                if totalApplyMs >= 50.0 {
                    PerfLogger.shared.log(String(
                        format: "[PERF PACK] '%@' apply=%.1fms (fx=%.1fms [ins=%.1f m=%.1f a1=%.1f a2=%.1f] rebuild=%@ audio=%.1fms)",
                        self.loadedPackName,
                        totalApplyMs,
                        fxTotalMs,
                        insertFxMs,
                        masterFxMs,
                        aux1FxMs,
                        aux2FxMs,
                        needsGraphRebuild ? "YES" : "NO",
                        audioMs
                    ))
                }

                print("[STEMPACKS] Caricato pack '\(self.loadedPackName)' [\(self.operatingMode.displayName)] (\(audioFiles.count) file)")

                if autoPlay {
                    self.playAll()
                }
            }
        }
    }

    /// Vero se il plugin è già esattamente nello stato salvato (parametri e
    /// ClassInfo): riapplicarlo costerebbe tempo e potrebbe troncarne la coda.
    private func isAlreadyInSavedState(_ data: Data?, parameterValues: [String: Float]?, on audioUnit: AVAudioUnit) -> Bool {
        guard liveParametersMatch(parameterValues, on: audioUnit) else { return false }
        guard let data = data else { return true }
        guard let saved = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let live = readLiveStateDictionary(for: audioUnit) else {
            return false
        }
        return (saved as NSDictionary).isEqual(to: live)
    }

    private func reapplySavedPluginStateIfMatching(
        _ config: FXSlotConfiguration?,
        to node: AVAudioUnit?
    ) -> Bool {
        guard let config = config,
              let descData = config.componentDescription,
              let node = node,
              descriptorMatches(node, descData),
              config.fullStateData != nil || config.parameterValues != nil else {
            return false
        }
        // Niente reset(): il nodo può essere già in riproduzione (autoPlay).
        applyFullState(
            config.fullStateData,
            to: node,
            parameterValues: config.parameterValues,
            resetAfterApply: false
        )
        applyBuiltInFXParameters(config.builtInParameters, to: node)
        return true
    }

    private func reapplySavedPluginStatesAfterPackLoad(
        preInsertConfigs: [FXSlotConfiguration?],
        insertConfigs: [FXSlotConfiguration?],
        masterConfig: FXSlotConfiguration?,
        aux1Config: FXSlotConfiguration?,
        aux2Config: FXSlotConfiguration?
    ) {
        for i in 0..<channels.count {
            let channel = channels[i]
            if i < preInsertConfigs.count,
               reapplySavedPluginStateIfMatching(preInsertConfigs[i], to: channel.preInsertFXNode) {
                channel.applyPreInsertBypassState()
            }
            if i < insertConfigs.count,
               reapplySavedPluginStateIfMatching(insertConfigs[i], to: channel.insertFXNode) {
                channel.applyInsertBypassState()
            }
        }
        _ = reapplySavedPluginStateIfMatching(masterConfig, to: masterFXNode)
        _ = reapplySavedPluginStateIfMatching(aux1Config, to: aux1CustomFXNode)
        if let aux2Node = aux2CustomFXNode,
           liveParametersMatch(aux2Config?.parameterValues, on: aux2Node) {
            // Già allineato: evita un secondo ripristino (altri ~280 ms).
        } else if reapplySavedPluginStateIfMatching(aux2Config, to: aux2CustomFXNode) {
            syncChannel8KnobsFromAux2Parameters()
        }
    }

    /// Applica i plugin di CH1-6 del nuovo pack senza fermare l'engine.
    /// Se il routing risultante non è valido ripiega sulla ricostruzione
    /// completa (coda troncata, ma audio funzionante).
    private func applyPackPluginsWithEngineRunning(
        preInsertPlans: [ResolvedFXSlotPlan],
        insertPlans: [ResolvedFXSlotPlan],
        mutation: () -> Void
    ) {
        let changedChannels = channels.filter {
            preInsertPlans[$0.index].requiresGraphRebuild || insertPlans[$0.index].requiresGraphRebuild
        }

        // La coda di un PAD che viene sostituito sfuma in ~25 ms: un taglio netto
        // farebbe un click che il delay di AUX2 ripeterebbe.
        var needsFade = false
        for channel in changedChannels where insertPlans[channel.index].requiresGraphRebuild {
            if channel.fadeOutInsertBeforeSwap() { needsFade = true }
        }
        if needsFade { Thread.sleep(forTimeInterval: 0.035) }

        isReconfiguringAudioGraph = true
        for channel in changedChannels {
            channel.removeMeterTap()
        }
        mutation()
        for channel in changedChannels {
            rewireRunningChannel(
                channel,
                preInsertChanged: preInsertPlans[channel.index].requiresGraphRebuild,
                insertChanged: insertPlans[channel.index].requiresGraphRebuild
            )
            channel.installMeterTap()
        }
        isReconfiguringAudioGraph = false

        if !changedChannels.allSatisfy({ isChannelLocalGraphValid($0) }) {
            print("[AUDIO GRAPH] Cambio a motore acceso non riuscito, ricostruzione completa.")
            performAudioGraphUpdate(resumeIfPlaying: false) {}
        } else {
            startEngine()
        }
    }

    private func applyResolvedSlotPlan(
        _ plan: ResolvedFXSlotPlan,
        slot: AuxPluginSlot,
        engineKeepsRunning: Bool = false
    ) {
        switch slot {
        case .channelPreInsert(let index):
            guard index >= 0 && index < min(6, channels.count) else { return }
            let channel = channels[index]

            switch plan {
            case .noChange:
                channel.applyPreInsertBypassState()

            case .clearToNone(let error):
                detachAndClearNode(channel.preInsertFXNode)
                channel.preInsertFXNode = nil
                channel.preInsertInputFormat = nil
                channel.preInsertOutputFormat = nil
                channel.preInsertPluginName = nil
                channel.preInsertPluginError = error

            case .keepExistingAndApplyState(let stateData, let builtInParameters, let parameterValues):
                if let target = channel.preInsertFXNode {
                    // A motore acceso niente reset(): il plugin sta suonando.
                    if !engineKeepsRunning ||
                        !isAlreadyInSavedState(stateData, parameterValues: parameterValues, on: target) {
                        applyFullState(
                            stateData,
                            to: target,
                            parameterValues: parameterValues,
                            resetAfterApply: !engineKeepsRunning
                        )
                    }
                    applyBuiltInFXParameters(builtInParameters, to: target)
                    channel.applyPreInsertBypassState()
                }
                channel.preInsertPluginError = nil

            case .applyCustomPlugin(let plugin, let name, let inFmt, let outFmt, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(channel.preInsertFXNode)
                channel.preInsertFXNode = plugin
                channel.preInsertInputFormat = inFmt
                channel.preInsertOutputFormat = outFmt
                channel.preInsertPluginName = name
                channel.preInsertPluginError = nil
                applyFullState(stateData, to: plugin, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: plugin)
                channel.applyPreInsertBypassState()

            case .applyBuiltIn(let type, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(channel.preInsertFXNode)
                let builtInNode = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
                channel.preInsertFXNode = builtInNode
                channel.preInsertInputFormat = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
                channel.preInsertOutputFormat = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))
                channel.preInsertPluginName = type.defaultDisplayName
                channel.preInsertPluginError = nil
                applyFullState(stateData, to: builtInNode, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: builtInNode)
                channel.applyPreInsertBypassState()

            case .failedPluginFallback(let error, _):
                detachAndClearNode(channel.preInsertFXNode)
                channel.preInsertFXNode = nil
                channel.preInsertInputFormat = nil
                channel.preInsertOutputFormat = nil
                channel.preInsertPluginName = nil
                channel.preInsertPluginError = error
            }

        case .channelInsert(let index):
            guard index >= 0 && index < channels.count else { return }
            let channel = channels[index]

            switch plan {
            case .noChange:
                channel.applyInsertBypassState()

            case .clearToNone(let error):
                detachAndClearNode(channel.insertFXNode)
                channel.insertFXNode = nil
                channel.insertInputFormat = nil
                channel.insertOutputFormat = nil
                channel.insertPluginName = nil
                channel.insertPluginError = error

            case .keepExistingAndApplyState(let stateData, let builtInParameters, let parameterValues):
                if let target = channel.insertFXNode {
                    // A motore acceso niente reset(): il plugin sta suonando.
                    if !engineKeepsRunning ||
                        !isAlreadyInSavedState(stateData, parameterValues: parameterValues, on: target) {
                        applyFullState(
                            stateData,
                            to: target,
                            parameterValues: parameterValues,
                            resetAfterApply: !engineKeepsRunning
                        )
                    }
                    applyBuiltInFXParameters(builtInParameters, to: target)
                    channel.applyInsertBypassState()
                }
                channel.insertPluginError = nil

            case .applyCustomPlugin(let plugin, let name, let inFmt, let outFmt, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(channel.insertFXNode)
                channel.insertFXNode = plugin
                channel.insertInputFormat = inFmt
                channel.insertOutputFormat = outFmt
                channel.insertPluginName = name
                channel.insertPluginError = nil
                applyFullState(stateData, to: plugin, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: plugin)
                channel.applyInsertBypassState()

            case .applyBuiltIn(let type, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(channel.insertFXNode)
                let builtInNode = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
                channel.insertFXNode = builtInNode
                channel.insertInputFormat = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
                channel.insertOutputFormat = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))
                channel.insertPluginName = type.defaultDisplayName
                channel.insertPluginError = nil
                applyFullState(stateData, to: builtInNode, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: builtInNode)
                channel.applyInsertBypassState()

            case .failedPluginFallback(let error, _):
                detachAndClearNode(channel.insertFXNode)
                channel.insertFXNode = nil
                channel.insertInputFormat = nil
                channel.insertOutputFormat = nil
                channel.insertPluginName = nil
                channel.insertPluginError = error
            }

        case .master:
            switch plan {
            case .noChange:
                break

            case .clearToNone(let error):
                detachAndClearNode(masterFXNode)
                masterFXNode = nil
                masterFXInputFormat = nil
                masterFXOutputFormat = nil
                masterPluginName = nil
                masterPluginError = error

            case .keepExistingAndApplyState(let stateData, let builtInParameters, let parameterValues):
                if let target = masterFXNode {
                    applyFullState(stateData, to: target, parameterValues: parameterValues)
                    applyBuiltInFXParameters(builtInParameters, to: target)
                }
                masterPluginError = nil

            case .applyCustomPlugin(let plugin, let name, let inFmt, let outFmt, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(masterFXNode)
                masterFXNode = plugin
                masterFXInputFormat = inFmt
                masterFXOutputFormat = outFmt
                masterPluginName = name
                masterPluginError = nil
                applyFullState(stateData, to: plugin, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: plugin)

            case .applyBuiltIn(let type, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(masterFXNode)
                let builtInNode = makeAuxEffectNode(for: type, aux: 0, reverbPreset: .largeHall)
                masterFXNode = builtInNode
                masterFXInputFormat = validatedPluginFormat(builtInNode.inputFormat(forBus: 0))
                masterFXOutputFormat = validatedPluginFormat(builtInNode.outputFormat(forBus: 0))
                masterPluginName = type.defaultDisplayName
                masterPluginError = nil
                applyFullState(stateData, to: builtInNode, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: builtInNode)

            case .failedPluginFallback(let error, _):
                detachAndClearNode(masterFXNode)
                masterFXNode = nil
                masterFXInputFormat = nil
                masterFXOutputFormat = nil
                masterPluginName = nil
                masterPluginError = error
            }

        case .aux1:
            switch plan {
            case .noChange, .clearToNone:
                break

            case .keepExistingAndApplyState(let stateData, let builtInParameters, let parameterValues):
                let target: AVAudioUnit = aux1CustomFXNode ?? aux1FXNode
                applyFullState(stateData, to: target, parameterValues: parameterValues)
                if aux1CustomFXNode == nil {
                    applyBuiltInFXParameters(builtInParameters, to: target, aux: 1)
                }
                aux1PluginError = nil

            case .applyBuiltIn(let type, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(aux1CustomFXNode)
                aux1CustomFXNode = nil
                aux1CustomInputFormat = nil
                aux1CustomOutputFormat = nil
                aux1PluginName = nil
                aux1PluginError = nil
                aux1EffectType = type
                aux1FXNode = makeAuxEffectNode(for: type, aux: 1)
                applyFullState(stateData, to: aux1FXNode, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: aux1FXNode, aux: 1)

            case .applyCustomPlugin(let plugin, let name, let inFmt, let outFmt, let stateData, _, let parameterValues):
                detachAndClearNode(aux1CustomFXNode)
                aux1CustomFXNode = plugin
                aux1CustomInputFormat = inFmt
                aux1CustomOutputFormat = outFmt
                aux1PluginName = name
                aux1PluginError = nil
                applyFullState(stateData, to: plugin, parameterValues: parameterValues)

            case .failedPluginFallback(let error, let fallbackType):
                detachAndClearNode(aux1CustomFXNode)
                aux1CustomFXNode = nil
                aux1CustomInputFormat = nil
                aux1CustomOutputFormat = nil
                aux1PluginName = nil
                aux1PluginError = error
                aux1EffectType = fallbackType
                aux1FXNode = makeAuxEffectNode(for: fallbackType, aux: 1)
            }

        case .aux2:
            switch plan {
            case .noChange, .clearToNone:
                break

            case .keepExistingAndApplyState(let stateData, let builtInParameters, let parameterValues):
                let target: AVAudioUnit = aux2CustomFXNode ?? aux2FXNode
                // J37 fisso su AUX2: ripristinare lo stato costa ~280 ms sul main
                // thread. Se i parametri vivi coincidono già con quelli salvati
                // (caso tipico cambiando pack) non c'è niente da fare.
                if aux2CustomFXNode != nil,
                   liveParametersMatch(parameterValues, on: target) {
                    aux2PluginError = nil
                    syncChannel8KnobsFromAux2Parameters()
                    break
                }
                applyFullState(stateData, to: target, parameterValues: parameterValues)
                if aux2CustomFXNode == nil {
                    applyBuiltInFXParameters(builtInParameters, to: target, aux: 2)
                }
                aux2PluginError = nil
                syncChannel8KnobsFromAux2Parameters()

            case .applyBuiltIn(let type, let stateData, let builtInParameters, let parameterValues):
                detachAndClearNode(aux2CustomFXNode)
                aux2CustomFXNode = nil
                aux2CustomInputFormat = nil
                aux2CustomOutputFormat = nil
                aux2PluginName = nil
                aux2PluginError = nil
                aux2EffectType = type
                aux2FXNode = makeAuxEffectNode(for: type, aux: 2)
                applyFullState(stateData, to: aux2FXNode, parameterValues: parameterValues)
                applyBuiltInFXParameters(builtInParameters, to: aux2FXNode, aux: 2)
                refreshAux2ParameterBindings()

            case .applyCustomPlugin(let plugin, let name, let inFmt, let outFmt, let stateData, _, let parameterValues):
                detachAndClearNode(aux2CustomFXNode)
                aux2CustomFXNode = plugin
                aux2CustomInputFormat = inFmt
                aux2CustomOutputFormat = outFmt
                aux2PluginName = name
                aux2PluginError = nil
                applyFullState(stateData, to: plugin, parameterValues: parameterValues)
                refreshAux2ParameterBindings()

            case .failedPluginFallback(let error, let fallbackType):
                detachAndClearNode(aux2CustomFXNode)
                aux2CustomFXNode = nil
                aux2CustomInputFormat = nil
                aux2CustomOutputFormat = nil
                aux2PluginName = nil
                aux2PluginError = error
                aux2EffectType = fallbackType
                aux2FXNode = makeAuxEffectNode(for: fallbackType, aux: 2)
                refreshAux2ParameterBindings()
            }
        }
    }

    func selectPreviousPack() {
        guard !setlistPacks.isEmpty else { return }

        highlightedPackIndex = max(
            0,
            highlightedPackIndex - 1
        )
    }

    func selectNextPack() {
        guard !setlistPacks.isEmpty else { return }

        highlightedPackIndex = min(
            setlistPacks.count - 1,
            highlightedPackIndex + 1
        )
    }

    // MARK: - Trasporto e Navigazione Brani
    /// `onScheduled` riceve l'istante in cui le tracce partono da zero.
    private func startLoadedChannelsSynchronously(onScheduled: ((UInt64) -> Void)? = nil) {
        PerfLogger.shared.withContext("playAll(start)") {
            let t0 = HostTimeClock.nowTicks()
            startEngine()

            guard engine.isRunning,
                  hasValidOutputFormat() else {
                isPlaying = false
                updateTransportLEDs()
                return
            }

            let readyChannels = ensureChannelsReadyForPlayback(channels)
            let t1 = HostTimeClock.nowTicks()

            // Prima prepariamo tutti i player.
            var channelsToStart: [AudioChannelStrip] = []
            for channel in readyChannels {
                if channel.prepareForSynchronizedStart() {
                    channelsToStart.append(channel)
                }
            }
            let t2 = HostTimeClock.nowTicks()

            guard !channelsToStart.isEmpty else {
                isPlaying = false
                updateTransportLEDs()
                return
            }

            // Un solo istante di partenza per tutti i player.
            let startHostTime = mach_absolute_time()
                + AVAudioTime.hostTime(forSeconds: 0.12)

            for channel in channelsToStart {
                channel.startAtHostTime(startHostTime)
            }
            onScheduled?(startHostTime)
            let t3 = HostTimeClock.nowTicks()

            isPlaying = true
            updateTransportLEDs()
            let t4 = HostTimeClock.nowTicks()

            let totalMs = HostTimeClock.milliseconds(from: t0, to: t4)
            if totalMs >= 40.0 {
                PerfLogger.shared.log(String(
                    format: "[PERF PLAY] start ch=%d total=%.1fms (ready=%.1f prep=%.1f play=%.1f ui=%.1f)",
                    channelsToStart.count,
                    totalMs,
                    HostTimeClock.milliseconds(from: t0, to: t1),
                    HostTimeClock.milliseconds(from: t1, to: t2),
                    HostTimeClock.milliseconds(from: t2, to: t3),
                    HostTimeClock.milliseconds(from: t3, to: t4)
                ))
            }
        }
    }

    private func resumeFromPauseSynchronously() {
        PerfLogger.shared.withContext("playAll(resume)") {
            let t0 = HostTimeClock.nowTicks()
            startEngine()

            guard engine.isRunning,
                  hasValidOutputFormat() else {
                isPlaying = false
                updateTransportLEDs()
                return
            }

            let readyChannels = ensureChannelsReadyForPlayback(channels)
            let t1 = HostTimeClock.nowTicks()

            var channelsToResume: [AudioChannelStrip] = []
            for channel in readyChannels {
                if channel.prepareResumeFromPause() {
                    channelsToResume.append(channel)
                }
            }
            let t2 = HostTimeClock.nowTicks()

            guard !channelsToResume.isEmpty else {
                isPlaying = false
                updateTransportLEDs()
                return
            }

            let startHostTime = mach_absolute_time()
                + AVAudioTime.hostTime(forSeconds: 0.12)

            for channel in channelsToResume {
                channel.startAtHostTime(startHostTime)
            }
            let t3 = HostTimeClock.nowTicks()

            isPlaying = true
            updateTransportLEDs()
            let t4 = HostTimeClock.nowTicks()

            let totalMs = HostTimeClock.milliseconds(from: t0, to: t4)
            if totalMs >= 40.0 {
                PerfLogger.shared.log(String(
                    format: "[PERF PLAY] resume ch=%d total=%.1fms (ready=%.1f prep=%.1f play=%.1f ui=%.1f)",
                    channelsToResume.count,
                    totalMs,
                    HostTimeClock.milliseconds(from: t0, to: t1),
                    HostTimeClock.milliseconds(from: t1, to: t2),
                    HostTimeClock.milliseconds(from: t2, to: t3),
                    HostTimeClock.milliseconds(from: t3, to: t4)
                ))
            }
        }
    }

    func loadSingleChannelFile(at index: Int, url: URL) {
        guard index >= 0 && index < min(6, channels.count) else {
            return
        }

        let wasPlaying = isPlaying
        originalStemURLsByChannel[index] = url
        channels[index].configureTrackShift(
            beats: channels[index].trackShiftBeats,
            bpm: activePackBPM
        )
        // I file freezati (_frozen) contengono già Gain/EQ/Pre-Insert: mai normalizzarli.
        let isFrozenFile = url.deletingLastPathComponent().lastPathComponent == "_frozen"
        channels[index].loadFile(
            url: url,
            loop: channels[index].isLooping,
            autoPlay: false,
            initialTrimSeconds: activePackTrimSeconds,
            skipNormalization: isFrozenFile
        )
        if operatingMode == .prepare {
            hasUnfrozenPrepareChanges = true
        }
        refreshHasLoadedStemState()

        if wasPlaying && ensureChannelReady(channels[index]) {
            channels[index].startAtHostTime(mach_absolute_time())
        }
    }

    func loadStem(at index: Int, url: URL) {
        loadSingleChannelFile(at: index, url: url)
    }

    func playAll() {
        if channels.contains(where: { $0.hasPausedPosition }) {
            resumeFromPauseSynchronously()
        } else {
            startLoadedChannelsSynchronously()
        }
    }

    func pauseAll() {
        PerfLogger.shared.withContext("pauseAll") {
            let pauseHostTime = mach_absolute_time()
            for channel in channels {
                channel.pausePlayback(atHostTime: pauseHostTime)
            }

            isPlaying = false
            updateTransportLEDs()
        }
    }

    func togglePlayPause() {
        if isPlaying {
            pauseAll()
        } else {
            playAll()
        }
    }

    func restartTrack() {
        PerfLogger.shared.withContext("restartTrack") {
            let shouldKeepPlaying = isPlaying

            for channel in channels {
                channel.clearPausedPosition()
            }

            if shouldKeepPlaying {
                startLoadedChannelsSynchronously()
            } else {
                isPlaying = false
                updateTransportLEDs()
            }
        }
    }

    func stopAll() {
        PerfLogger.shared.withContext("stopAll") {
            for channel in channels {
                channel.clearPausedPosition()
            }

            isPlaying = false
            updateTransportLEDs()
        }
    }

    func handleRightArrow() {
        togglePlayPause()
    }

    func handleLeftArrow() {
        restartTrack()
    }

    // MARK: - CoreMIDI (Novation Launch Control XL)

    private func setupMIDI() {
        let clientStatus = MIDIClientCreateWithBlock(
            "LiveStemPlayerMIDIClient" as CFString,
            &midiClient
        ) { [weak self] notification in
            if notification.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async {
                    print("[MIDI OUT] Setup MIDI cambiato: ricontrollo porte")
                    self?.connectAllMIDISources()
                    self?.refreshMIDIDestination()
                }
            }
        }

        guard clientStatus == noErr else {
            print("[MIDI ERROR] MIDIClientCreate fallito: \(clientStatus)")
            return
        }

        let portStatus = MIDIInputPortCreateWithBlock(
            midiClient,
            "LiveStemPlayerInput" as CFString,
            &midiInputPort
        ) { [weak self] packetList, _ in
            self?.handleMIDIPacketList(packetList)
        }

        guard portStatus == noErr else {
            print("[MIDI ERROR] MIDIInputPortCreate fallito: \(portStatus)")
            return
        }

        connectAllMIDISources()
        setupMIDIOutput()
    }

    private func connectAllMIDISources() {
        guard midiInputPort != 0 else { return }

        let sourceCount = MIDIGetNumberOfSources()
        var currentSources = Set<MIDIEndpointRef>()

        for i in 0..<sourceCount {
            let src = MIDIGetSource(i)
            currentSources.insert(src)

            if connectedMIDISources.contains(src) {
                continue
            }

            var nameRef: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(
                src,
                kMIDIPropertyDisplayName,
                &nameRef
            )

            let name = (nameRef?.takeRetainedValue() as String?) ??
                "Sorgente \(i)"

            let status = MIDIPortConnectSource(
                midiInputPort,
                src,
                nil
            )

            if status == noErr {
                connectedMIDISources.insert(src)
                print("[MIDI] Connesso a: \(name)")
            } else {
                print("[MIDI ERROR] Connessione a \(name) fallita: \(status)")
            }
        }

        let removedSources = connectedMIDISources.subtracting(currentSources)
        for staleSource in removedSources {
            MIDIPortDisconnectSource(midiInputPort, staleSource)
            connectedMIDISources.remove(staleSource)
        }
    }

    private func isContinuousMIDICC(_ type: UInt8, number: UInt8) -> Bool {
        guard type == 0xB0 else { return false }
        switch number {
        case 13...20, 29...36, 49...56, 77...84:
            return true
        default:
            return false
        }
    }

    private func handleMIDIPacketList(
        _ packetList: UnsafePointer<MIDIPacketList>
    ) {
        let arrivalTicks = HostTimeClock.nowTicks()
        let numPackets = packetList.pointee.numPackets
        guard numPackets > 0 else { return }

        let align = MemoryLayout<MIDIPacket>.alignment
        let packetOffset = (MemoryLayout<UInt32>.size + align - 1) & ~(align - 1)

        var packetPtr = UnsafeMutablePointer<MIDIPacket>(
            mutating: UnsafeRawPointer(packetList)
                .advanced(by: packetOffset)
                .assumingMemoryBound(to: MIDIPacket.self)
        )

        var parsedMessages: [(type: UInt8, number: UInt8, value: UInt8)] = []
        parsedMessages.reserveCapacity(Int(numPackets))

        for _ in 0..<numPackets {
            let packetLength = Int(packetPtr.pointee.length)

            withUnsafeBytes(of: packetPtr.pointee.data) { rawData in
                let count = min(packetLength, rawData.count)
                parseMIDIBytes(rawData, count: count, into: &parsedMessages)
            }

            packetPtr = MIDIPacketNext(packetPtr)
        }

        guard !parsedMessages.isEmpty else { return }

        // Priorita' all'audio: fader (CC 77-84) e mandate AUX dei CH1-7
        // (AUX2 = CC 13-19, AUX1 = CC 29-35) vengono applicati subito, qui sul
        // thread CoreMIDI. Il main thread (drain qui sotto) aggiorna solo la
        // UI, quando ha tempo: una GUI lenta non ritarda piu' l'audio.
        midiFaderStripsLock.lock()
        let faderStrips = midiFaderStrips
        midiFaderStripsLock.unlock()
        for msg in parsedMessages where msg.type == 0xB0 {
            let norm = Double(msg.value) / 127.0
            switch msg.number {
            case 77...84:
                let ch = Int(msg.number) - 77
                guard ch < faderStrips.count else { continue }
                faderStrips[ch].applyFaderAudioFromMIDIThread(Float(norm))
            case 13...20:
                let ch = Int(msg.number) - 13
                guard ch < faderStrips.count else { continue }
                faderStrips[ch].applyAuxSendAudioFromMIDIThread(aux: 2, value: norm * 100.0)
            case 29...36:
                let ch = Int(msg.number) - 29
                guard ch < faderStrips.count else { continue }
                faderStrips[ch].applyAuxSendAudioFromMIDIThread(aux: 1, value: norm * 100.0)
            default:
                continue
            }
        }

        var shouldScheduleDrain = false
        midiPendingLock.lock()
        if pendingMIDIFirstArrivalTicks == 0 {
            pendingMIDIFirstArrivalTicks = arrivalTicks
        }
        pendingMIDIIncomingCount += parsedMessages.count

        for msg in parsedMessages {
            if isContinuousMIDICC(msg.type, number: msg.number) {
                let key = (UInt16(msg.type) << 8) | UInt16(msg.number)
                if pendingContinuousCCValues[key] == nil {
                    pendingContinuousCCOrder.append(key)
                }
                pendingContinuousCCValues[key] = msg.value
            } else {
                pendingDiscreteMIDI.append((msg.type, msg.number, msg.value, arrivalTicks))
            }
        }

        if !isMIDIDrainScheduled {
            isMIDIDrainScheduled = true
            shouldScheduleDrain = true
        }
        midiPendingLock.unlock()

        if shouldScheduleDrain {
            DispatchQueue.main.async { [weak self] in
                self?.drainPendingMIDIMessages()
            }
        }
    }

    private func drainPendingMIDIMessages() {
        PerfLogger.shared.withContext("MIDI") {
            midiPendingLock.lock()
            let discrete = pendingDiscreteMIDI
            let ccOrder = pendingContinuousCCOrder
            let ccValues = pendingContinuousCCValues
            let firstArrival = pendingMIDIFirstArrivalTicks
            let incomingCount = pendingMIDIIncomingCount

            pendingDiscreteMIDI.removeAll(keepingCapacity: true)
            pendingContinuousCCOrder.removeAll(keepingCapacity: true)
            pendingContinuousCCValues.removeAll(keepingCapacity: true)
            pendingMIDIFirstArrivalTicks = 0
            pendingMIDIIncomingCount = 0
            isMIDIDrainScheduled = false
            midiPendingLock.unlock()

            let appliedCount = discrete.count + ccOrder.count
            guard appliedCount > 0 else { return }

            let mainStartTicks = HostTimeClock.nowTicks()
            let queueDelayMs = firstArrival != 0
                ? HostTimeClock.milliseconds(from: firstArrival, to: mainStartTicks)
                : 0.0

            var lastMsg: (type: UInt8, number: UInt8, value: UInt8) = (0, 0, 0)

            for msg in discrete {
                lastMsg = (msg.type, msg.number, msg.value)
                dispatchMIDIMessage(
                    type: msg.type,
                    number: msg.number,
                    value: msg.value,
                    arrivalTicks: msg.arrivalTicks
                )
            }

            for key in ccOrder {
                guard let val = ccValues[key] else { continue }
                let type = UInt8((key >> 8) & 0xFF)
                let number = UInt8(key & 0xFF)
                lastMsg = (type, number, val)
                dispatchMIDIMessage(
                    type: type,
                    number: number,
                    value: val
                )
            }

            let execMs = HostTimeClock.milliseconds(from: mainStartTicks)
            if queueDelayMs >= 120.0 || execMs >= 15.0 {
                PerfLogger.shared.log(String(
                    format: "[LAG MIDI] queueDelay=%.1fms exec=%.1fms in=%d applied=%d last=0x%02X/%d/%d",
                    queueDelayMs,
                    execMs,
                    incomingCount,
                    appliedCount,
                    lastMsg.type,
                    lastMsg.number,
                    lastMsg.value
                ))
            }
        }
    }

    private func parseMIDIBytes(
        _ bytes: UnsafeRawBufferPointer,
        count: Int,
        into messages: inout [(type: UInt8, number: UInt8, value: UInt8)]
    ) {
        var index = 0

        while index < count {
            let status = bytes[index]

            // Messaggi SysEx: salta fino a 0xF7 o fine pacchetto.
            if status == 0xF0 {
                index += 1
                while index < count && bytes[index] != 0xF7 {
                    index += 1
                }
                if index < count {
                    index += 1
                }
                continue
            }

            // Messaggi Real-Time single-byte (0xF8...0xFF)
            if status >= 0xF8 {
                index += 1
                continue
            }

            let msgType = status & 0xF0

            // Messaggi a 2 byte (Program Change, Channel Pressure)
            if msgType == 0xC0 || msgType == 0xD0 {
                index += 2
                continue
            }

            // Messaggi a 3 byte (Note Off, Note On, Poly Pressure, CC, Pitch Bend)
            if (msgType == 0x80 || msgType == 0x90 || msgType == 0xA0 || msgType == 0xB0 || msgType == 0xE0),
               index + 2 < count {
                if msgType == 0xB0 || msgType == 0x90 || msgType == 0x80 {
                    messages.append((msgType, bytes[index + 1], bytes[index + 2]))
                }
                index += 3
            } else {
                index += 1
            }
        }
    }

    private func dispatchMIDIMessage(
        type: UInt8,
        number: UInt8,
        value: UInt8,
        arrivalTicks: UInt64 = HostTimeClock.nowTicks()
    ) {
        if !isContinuousMIDICC(type, number: number) {
            print(
                String(
                    format: "[MIDI IN] type=0x%02X num=%d val=%d",
                    type,
                    number,
                    value
                )
            )
        }

        let row1Aux2CC: [UInt8] =
            [13, 14, 15, 16, 17, 18, 19, 20]

        let row2Aux1CC: [UInt8] =
            [29, 30, 31, 32, 33, 34, 35, 36]

        let row3FilterCC: [UInt8] =
            [49, 50, 51, 52, 53, 54, 55, 56]

        let faderCC: [UInt8] =
            [77, 78, 79, 80, 81, 82, 83, 84]

        let muteNotes: [UInt8] =
            [41, 42, 43, 44, 57, 58, 59, 60]

        let effectNotes: [UInt8] =
            [73, 74, 75, 76, 89, 90, 91, 92]

        // MARK: Control Change

        if type == 0xB0 {
            let norm = Double(value) / 127.0

            if let ch = row1Aux2CC.firstIndex(of: number),
               ch < channels.count {
                channels[ch].setAux2FromMIDI(
                    norm * 100.0,
                    audioAlreadyApplied: channels[ch].canApplyAuxSendFromMIDIThread
                )
                return
            }

            if let ch = row2Aux1CC.firstIndex(of: number),
               ch < channels.count {
                let maxVal = (ch == 7) ? 1000.0 : 100.0
                // CH1-7: volume della mandata gia' applicato sul thread
                // CoreMIDI. CH8 (J37) resta applicato qui.
                channels[ch].setAux1FromMIDI(
                    norm * maxVal,
                    audioAlreadyApplied: channels[ch].canApplyAuxSendFromMIDIThread
                )
                return
            }

            if let ch = row3FilterCC.firstIndex(of: number),
               ch < channels.count {
                channels[ch].setFilterFromMIDI(norm * 100.0)
                return
            }

            if let ch = faderCC.firstIndex(of: number),
               ch < channels.count {
                // Il volume audio l'ha gia' applicato handleMIDIPacketList
                // sul thread CoreMIDI: qui si aggiorna solo il modello/UI.
                channels[ch].setFaderFromMIDI(Float(norm), audioAlreadyApplied: true)
                return
            }

            if value > 0 {
                switch number {
                case 104:
                    selectPreviousPack()

                case 105:
                    selectNextPack()

                case 106:
                    handleLeftArrow()

                case 107:
                    handleRightArrow()

                default:
                    break
                }
            }

            return
        }

        // MARK: Note On / Note Off

        guard type == 0x90 || type == 0x80 else {
            return
        }

        // Pulsanti FX.
        if let ch = effectNotes.firstIndex(of: number),
           ch < channels.count {

            if type == 0x90 && value > 0 {
                guard !pressedEffectNotes.contains(number) else {
                    return
                }

                pressedEffectNotes.insert(number)
                channels[ch].isInsertActive.toggle()

                print(
                    "[FX] CH \(ch + 1): " +
                    "\(channels[ch].isInsertActive ? "ON" : "OFF")"
                )

            } else {
                pressedEffectNotes.remove(number)
            }

            return
        }

        guard type == 0x90 && value > 0 else {
            return
        }

        // Pulsanti Mute.
        if let ch = muteNotes.firstIndex(of: number),
           ch < channels.count {
            channels[ch].isMuted.toggle()
            return
        }

        // Pulsante Device.
        if number == 105 {
            loadHighlightedPack(autoPlay: false)
            return
        }

        // Pulsante Solo (N107) -> Tap Tempo.
        if number == 107 {
            tapBPMTempo(atHostTime: arrivalTicks)
            return
        }

        // Pulsante Record Arm (N108) -> REC / STOP REC.
        if number == 108 {
            toggleSessionRecording()
            return
        }
    }

    // MARK: - Osservazione stati canali

    private func observeChannelStates() {
        sessionRecorder.$isRecording
            .dropFirst()
            .sink { [weak self] isRecording in
                self?.updateRecordLED(isRecording: isRecording)
            }
            .store(in: &channelStateSubscriptions)

        for channel in channels {
            channel.$isMuted
                .dropFirst()
                .sink { [weak self, weak channel] isMuted in
                    guard let self = self,
                          let channel = channel else {
                        return
                    }

                    self.updateMuteLED(
                        channel,
                        isMuted: isMuted
                    )
                }
                .store(in: &channelStateSubscriptions)

            channel.$isInsertActive
                .dropFirst()
                .sink { [weak self, weak channel] isInsertActive in
                    guard let self = self,
                          let channel = channel else {
                        return
                    }

                    self.updateFXLED(
                        channel,
                        isInsertActive: isInsertActive
                    )
                }
                .store(in: &channelStateSubscriptions)

            if channel.index == 7 {
                channel.onAux1ValueChanged = { [weak self] newValue in
                    guard let self = self,
                          !self.isSyncingAux2PluginKnobs else {
                        return
                    }
                    self.applyChannel8KnobToAux2Time(newValue)
                }

                channel.onAux2ValueChanged = { [weak self] newValue in
                    guard let self = self,
                          !self.isSyncingAux2PluginKnobs else {
                        return
                    }
                    self.applyChannel8KnobToAux2Feedback(newValue)
                }
            }

            if channel.index < 6 {
                channel.onPlaybackReachedEnd = { [weak self] in
                    self?.handleChannelPlaybackEnded()
                }
                channel.onPreInsertParamsChanged = { [weak self] in
                    guard let self = self,
                          !self.isApplyingPackConfigurationState,
                          self.operatingMode == .prepare,
                          !self.hasUnfrozenPrepareChanges else {
                        return
                    }
                    self.hasUnfrozenPrepareChanges = true
                }
                channel.onStudioEQParamsChanged = { [weak self] in
                    guard let self = self,
                          !self.isApplyingPackConfigurationState,
                          self.operatingMode == .prepare,
                          !self.hasUnfrozenPrepareChanges else {
                        return
                    }
                    self.hasUnfrozenPrepareChanges = true
                }
            }
        }
    }

    private func handleChannelPlaybackEnded() {
        guard isPlaying else { return }
        if !channels.contains(where: { $0.isPlaybackActive }) {
            PerfLogger.shared.log("[PLAYBACK] Tutti gli stem finiti -> stop")
            stopAll()
        }
    }

    // MARK: - CH8 Knobs -> AUX2 (J37 Time / Feedback)

    private func clearAux2ParameterObserver() {
        if let tree = aux2ObservedParameterTree,
           let token = aux2ParameterObserverToken {
            tree.removeParameterObserver(token)
        }
        aux2ObservedParameterTree = nil
        aux2ParameterObserverToken = nil
        lastControllerAux2TimeWriteTicks = 0
        lastControllerAux2FeedbackWriteTicks = 0
    }

    private func bestDelayTimeParameter(in params: [AUParameter]) -> AUParameter? {
        let excludedTokens = [
            "sync", "bpm", "note", "mode", "type", "link",
            "bypass", "flutter", "wow", "speed", "level",
            "gain", "mix", "wet", "dry", "hp", "lp",
            "highpass", "lowpass", "saturation", "sat",
            "noise", "hiss", "model", "formula", "bias",
            "feedback", "fdbk", "fbk", "ping", "mute", "enable"
        ]

        var best: (param: AUParameter, score: Int)?

        for param in params {
            guard param.maxValue > param.minValue else { continue }
            let name = param.displayName.lowercased()
            let ident = param.identifier.lowercased()
            let combined = "\(name) \(ident)"

            if excludedTokens.contains(where: { combined.contains($0) }) {
                continue
            }

            var score = 0
            if name == "delay time" || ident == "delay time" {
                score = 100
            } else if combined.contains("delay") && combined.contains("time") {
                score = 90
            } else if name == "time" || ident == "time" {
                score = 75
            } else if combined.contains("delay") {
                score = 60
            } else if combined.contains("time") {
                score = 45
            }

            guard score > 0 else { continue }
            if param.flags.contains(.flag_IsWritable) {
                score += 10
            }
            if param.unit == .milliseconds || param.unit == .seconds {
                score += 5
            }

            if best == nil || score > best!.score {
                best = (param, score)
            }
        }

        return best?.param
    }

    private func bestFeedbackParameter(
        in params: [AUParameter],
        excluding excludedParam: AUParameter?
    ) -> AUParameter? {
        let excludedTokens = [
            "hp", "lp", "highpass", "lowpass", "freq",
            "filter", "eq", "mode", "type", "bypass",
            "link", "sync", "mute", "enable"
        ]

        var best: (param: AUParameter, score: Int)?

        for param in params {
            if let excludedParam = excludedParam,
               param.address == excludedParam.address {
                continue
            }
            guard param.maxValue > param.minValue else { continue }

            let name = param.displayName.lowercased()
            let ident = param.identifier.lowercased()
            let combined = "\(name) \(ident)"

            if excludedTokens.contains(where: { combined.contains($0) }) {
                continue
            }

            var score = 0
            if name == "feedback" || ident == "feedback" {
                score = 100
            } else if name == "delay feedback" || ident == "delay feedback" {
                score = 95
            } else if combined.contains("feedback") {
                score = 85
            } else if combined.contains("fdbk") || combined.contains("fbk") {
                score = 75
            } else if combined.contains("regen") || combined.contains("repeat") {
                score = 60
            }

            guard score > 0 else { continue }
            if param.flags.contains(.flag_IsWritable) {
                score += 10
            }

            if best == nil || score > best!.score {
                best = (param, score)
            }
        }

        return best?.param
    }

    private func refreshAux2ParameterBindings() {
        clearAux2ParameterObserver()
        aux2TimeParameter = nil
        aux2FeedbackParameter = nil
        aux2TimeBounds = (0.0, 1.0)
        aux2TimeCurve = []

        guard let plugin = aux2CustomFXNode,
              let tree = plugin.auAudioUnit.parameterTree else {
            syncChannel8KnobsFromAux2Parameters()
            return
        }

        let allParams = tree.allParameters

        let timeParam = bestDelayTimeParameter(in: allParams)
        let fbkParam = bestFeedbackParameter(in: allParams, excluding: timeParam)

        aux2TimeParameter = timeParam
        aux2FeedbackParameter = fbkParam

        if let timeParam = timeParam {
            calibrateAux2TimeCurve(for: timeParam)
        }

        print("[CH8 -> AUX2] Time='\(timeParam?.displayName ?? "nessuno")', Feedback='\(fbkParam?.displayName ?? "nessuno")'")

        if timeParam != nil || fbkParam != nil {
            let timeAddress = timeParam?.address
            let fbkAddress = fbkParam?.address

            aux2ObservedParameterTree = tree
            aux2ParameterObserverToken = tree.token(byAddingParameterObserver: { [weak self] address, _ in
                guard address == timeAddress || address == fbkAddress else {
                    return
                }
                let callbackTicks = HostTimeClock.nowTicks()
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    let delayMs = HostTimeClock.milliseconds(from: callbackTicks)
                    let nowTicks = HostTimeClock.nowTicks()
                    if self.aux2ObserverWindowStartTicks == 0 {
                        self.aux2ObserverWindowStartTicks = nowTicks
                    }
                    self.aux2ObserverBurstCount += 1
                    let winMs = HostTimeClock.milliseconds(from: self.aux2ObserverWindowStartTicks, to: nowTicks)
                    if delayMs >= 120.0 {
                        PerfLogger.shared.log(String(format: "[LAG AUX2] observer->main delay=%.1f ms", delayMs))
                    }
                    if winMs >= 500.0 {
                        if self.aux2ObserverBurstCount >= 80 {
                            PerfLogger.shared.log(String(
                                format: "[PERF AUX2] parameterObserver burst=%d in %.0f ms",
                                self.aux2ObserverBurstCount,
                                winMs
                            ))
                        }
                        self.aux2ObserverWindowStartTicks = nowTicks
                        self.aux2ObserverBurstCount = 0
                    }

                    self.syncChannel8KnobsFromAux2Parameters()
                }
            })
        }

        syncChannel8KnobsFromAux2Parameters()
    }

    private func formattedDisplayValue(for param: AUParameter, at value: Float) -> String {
        var v: AUValue = value
        return param.string(fromValue: &v)
    }

    private func parseMilliseconds(from rawString: String, param: AUParameter) -> Float? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/") else {
            return nil
        }

        let lower = trimmed.lowercased()
        let hasExplicitMs = lower.contains("ms")
        let hasExplicitSec = !hasExplicitMs && lower.contains("s")

        var rawToken = ""
        var started = false
        for ch in trimmed {
            if ch.isNumber || ch == "." || ch == "," || (ch == "-" && !started) {
                rawToken.append(ch)
                started = true
            } else if started {
                break
            }
        }

        guard !rawToken.isEmpty else { return nil }

        var normalizedToken = rawToken
        if normalizedToken.contains(",") && normalizedToken.contains(".") {
            normalizedToken = normalizedToken.replacingOccurrences(of: ",", with: "")
        } else if let commaIdx = normalizedToken.lastIndex(of: ",") {
            let afterCount = normalizedToken.distance(from: commaIdx, to: normalizedToken.endIndex) - 1
            if afterCount == 3 && !normalizedToken.hasPrefix("0,") {
                normalizedToken = normalizedToken.replacingOccurrences(of: ",", with: "")
            } else {
                normalizedToken = normalizedToken.replacingOccurrences(of: ",", with: ".")
            }
        }

        guard let numeric = Float(normalizedToken), numeric.isFinite else {
            return nil
        }

        if hasExplicitMs {
            return numeric
        }
        if hasExplicitSec {
            return numeric * 1000.0
        }

        let unitIsSeconds = (param.unit == .seconds)
            || (param.unitName?.lowercased().hasPrefix("s") == true)
        if unitIsSeconds && abs(numeric) <= 20.0 {
            return numeric * 1000.0
        }

        return numeric
    }

    private func fallbackEffectiveTimeRange(for param: AUParameter) -> (min: Float, max: Float) {
        let rawMin = param.minValue
        let rawMax = param.maxValue
        guard rawMax > rawMin else {
            return (rawMin, rawMax)
        }

        if rawMax > 1000.0 {
            let low = min(rawMin, 1000.0)
            return (low, 1000.0)
        }

        let unitIsSeconds = (param.unit == .seconds)
            || (param.unitName?.lowercased().hasPrefix("s") == true)
        if unitIsSeconds || (rawMin >= 0.0 && rawMax > 1.0 && rawMax <= 10.0) {
            let cappedMax = min(rawMax, 1.0)
            return (min(rawMin, cappedMax), max(rawMin, cappedMax))
        }

        return (rawMin, rawMax)
    }

    private func calibrateAux2TimeCurve(for param: AUParameter) {
        let rawMin = param.minValue
        let rawMax = param.maxValue
        aux2TimeCurve = []

        guard rawMax > rawMin else {
            aux2TimeBounds = (rawMin, rawMax)
            return
        }

        let minText = formattedDisplayValue(for: param, at: rawMin)
        let maxText = formattedDisplayValue(for: param, at: rawMax)
        let parsedMinMs = parseMilliseconds(from: minText, param: param)
        let parsedMaxMs = parseMilliseconds(from: maxText, param: param)

        var effectiveMax = rawMax

        if let minMs = parsedMinMs, let maxMs = parsedMaxMs, maxMs > minMs {
            if maxMs > 1000.0 {
                if minMs >= 1000.0 {
                    effectiveMax = rawMin
                } else {
                    var lo = rawMin
                    var hi = rawMax
                    for _ in 0..<24 {
                        let mid = 0.5 * (lo + hi)
                        let midText = formattedDisplayValue(for: param, at: mid)
                        guard let midMs = parseMilliseconds(from: midText, param: param) else {
                            break
                        }
                        if midMs <= 1000.0 {
                            lo = mid
                        } else {
                            hi = mid
                        }
                    }
                    effectiveMax = lo
                }
            }
            aux2TimeBounds = (min: rawMin, max: effectiveMax)
        } else {
            aux2TimeBounds = fallbackEffectiveTimeRange(for: param)
            effectiveMax = aux2TimeBounds.max
        }

        let span = effectiveMax - rawMin
        if span > 0, parsedMinMs != nil {
            let steps = 24
            var points: [(auValue: Float, ms: Float)] = []
            points.reserveCapacity(steps + 1)
            var valid = true
            var lastMs: Float = -Float.greatestFiniteMagnitude

            for i in 0...steps {
                let t = Float(i) / Float(steps)
                let auVal = (i == steps) ? effectiveMax : (rawMin + t * span)
                let text = formattedDisplayValue(for: param, at: auVal)
                guard let ms = parseMilliseconds(from: text, param: param), ms >= lastMs - 0.01 else {
                    valid = false
                    break
                }
                let clampedMs = min(1000.0, max(lastMs, ms))
                points.append((auValue: auVal, ms: clampedMs))
                lastMs = clampedMs
            }

            if valid,
               let first = points.first,
               let last = points.last,
               last.ms > first.ms {
                aux2TimeCurve = points
            }
        }

        let effectiveMaxText = formattedDisplayValue(for: param, at: aux2TimeBounds.max)
        print("[CH8 -> AUX2] Time='\(param.displayName)' raw=\(rawMin)...\(rawMax) unit=\(param.unit.rawValue)(\(param.unitName ?? "")) display='\(minText)'...'\(maxText)' -> calibrated=\(aux2TimeBounds.min)...\(aux2TimeBounds.max) ('\(minText)'...'\(effectiveMaxText)') curvePts=\(aux2TimeCurve.count)")
    }

    private func normalizedKnobValue(for param: AUParameter) -> Double {
        let span = param.maxValue - param.minValue
        guard span > 0 else { return 0.0 }
        let ratio = Double((param.value - param.minValue) / span)
        return min(100.0, max(0.0, ratio * 100.0))
    }

    private func normalizedTimeKnobValue(for param: AUParameter) -> Double {
        if let first = aux2TimeCurve.first, let last = aux2TimeCurve.last {
            let val = param.value
            if val <= first.auValue { return 0.0 }
            if val >= last.auValue { return 1000.0 }

            for idx in 0..<(aux2TimeCurve.count - 1) {
                let p0 = aux2TimeCurve[idx]
                let p1 = aux2TimeCurve[idx + 1]
                if val <= p1.auValue {
                    let segSpan = p1.auValue - p0.auValue
                    let frac = segSpan > 0 ? (val - p0.auValue) / segSpan : 0.0
                    let ms = p0.ms + frac * (p1.ms - p0.ms)
                    return min(1000.0, max(0.0, Double(ms)))
                }
            }
            return 1000.0
        }

        let span = aux2TimeBounds.max - aux2TimeBounds.min
        guard span > 0 else { return 0.0 }
        let ratio = Double((param.value - aux2TimeBounds.min) / span)
        return min(1000.0, max(0.0, ratio * 1000.0))
    }

    private func syncChannel8KnobsFromAux2Parameters() {
        guard channels.count > 7 else { return }
        let ch8 = channels[7]

        isSyncingAux2PluginKnobs = true
        defer { isSyncingAux2PluginKnobs = false }

        let canSyncTime = lastControllerAux2TimeWriteTicks == 0 ||
            HostTimeClock.milliseconds(from: lastControllerAux2TimeWriteTicks) >= 200.0
        let canSyncFeedback = lastControllerAux2FeedbackWriteTicks == 0 ||
            HostTimeClock.milliseconds(from: lastControllerAux2FeedbackWriteTicks) >= 200.0

        if aux2CustomFXNode != nil {
            if canSyncTime, let timeParam = aux2TimeParameter {
                let target = normalizedTimeKnobValue(for: timeParam)
                if abs(ch8.aux1Value - target) > 0.5 {
                    ch8.aux1Value = target
                }
            }
            if canSyncFeedback, let fbkParam = aux2FeedbackParameter {
                let target = normalizedKnobValue(for: fbkParam)
                if abs(ch8.aux2Value - target) > 0.1 {
                    ch8.aux2Value = target
                }
            }
        } else if aux2EffectType == .delay {
            let timeNorm = min(1000.0, max(0.0, aux2DelayTime * 1000.0))
            let fbkNorm = min(100.0, max(0.0, Double(aux2DelayFeedback) / 0.95))
            if canSyncTime && abs(ch8.aux1Value - timeNorm) > 0.5 {
                ch8.aux1Value = timeNorm
            }
            if canSyncFeedback && abs(ch8.aux2Value - fbkNorm) > 0.1 {
                ch8.aux2Value = fbkNorm
            }
        }
    }

    private func resolvedAux2TimeAUValue(
        forMilliseconds milliseconds: Double,
        parameter timeParam: AUParameter,
        refineWithDisplayParsing: Bool
    ) -> Float {
        let clampedMs = Float(min(1000.0, max(0.0, milliseconds)))

        if let first = aux2TimeCurve.first, let last = aux2TimeCurve.last {
            if clampedMs <= first.ms {
                return first.auValue
            }
            if clampedMs >= last.ms {
                return last.auValue
            }
            for idx in 0..<(aux2TimeCurve.count - 1) {
                let p0 = aux2TimeCurve[idx]
                let p1 = aux2TimeCurve[idx + 1]
                if clampedMs <= p1.ms {
                    if refineWithDisplayParsing {
                        var lo = p0.auValue
                        var hi = p1.auValue
                        var parsedOK = true
                        for _ in 0..<20 {
                            let mid = 0.5 * (lo + hi)
                            let text = formattedDisplayValue(for: timeParam, at: mid)
                            guard let midMs = parseMilliseconds(from: text, param: timeParam) else {
                                parsedOK = false
                                break
                            }
                            if midMs < clampedMs {
                                lo = mid
                            } else {
                                hi = mid
                            }
                        }
                        if parsedOK {
                            return 0.5 * (lo + hi)
                        }
                    }

                    let msSpan = p1.ms - p0.ms
                    let frac = msSpan > 0 ? (clampedMs - p0.ms) / msSpan : 0.0
                    return p0.auValue + frac * (p1.auValue - p0.auValue)
                }
            }
            return last.auValue
        }

        let ratio = clampedMs / 1000.0
        return aux2TimeBounds.min + ratio * (aux2TimeBounds.max - aux2TimeBounds.min)
    }

    private func applyDefaultDelayTempoToAux2(milliseconds: Double = 254.0) {
        if let timeParam = aux2TimeParameter {
            let target = resolvedAux2TimeAUValue(
                forMilliseconds: milliseconds,
                parameter: timeParam,
                refineWithDisplayParsing: true
            )
            timeParam.setValue(target, originator: nil)
            syncChannel8KnobsFromAux2Parameters()
        } else if aux2CustomFXNode == nil && aux2EffectType == .delay {
            aux2DelayTime = min(1.0, max(0.0, milliseconds / 1000.0))
            syncChannel8KnobsFromAux2Parameters()
        }
    }

    private func applyChannel8KnobToAux2Time(_ knobValue: Double) {
        let startTicks = HostTimeClock.nowTicks()
        lastControllerAux2TimeWriteTicks = startTicks

        let clamped = min(1000.0, max(0.0, knobValue))
        let ratio = Float(clamped / 1000.0)

        if let timeParam = aux2TimeParameter {
            let target = resolvedAux2TimeAUValue(
                forMilliseconds: clamped,
                parameter: timeParam,
                refineWithDisplayParsing: false
            )
            timeParam.setValue(target, originator: aux2ParameterObserverToken)
        } else if aux2CustomFXNode == nil && aux2EffectType == .delay {
            aux2DelayTime = Double(ratio) * 1.0
        }

        let execMs = HostTimeClock.milliseconds(from: startTicks)
        if execMs >= 8.0 {
            PerfLogger.shared.log(String(format: "[LAG AUX2] setValue Time=%.2f ms (val=%.1f)", execMs, knobValue))
        }
    }

    private func applyChannel8KnobToAux2Feedback(_ knobValue: Double) {
        let startTicks = HostTimeClock.nowTicks()
        lastControllerAux2FeedbackWriteTicks = startTicks

        let clamped = min(100.0, max(0.0, knobValue))
        let ratio = Float(clamped / 100.0)

        if let fbkParam = aux2FeedbackParameter {
            let target = fbkParam.minValue + ratio * (fbkParam.maxValue - fbkParam.minValue)
            fbkParam.setValue(target, originator: aux2ParameterObserverToken)
        } else if aux2CustomFXNode == nil && aux2EffectType == .delay {
            aux2DelayFeedback = ratio * 95.0
        }

        let execMs = HostTimeClock.milliseconds(from: startTicks)
        if execMs >= 8.0 {
            PerfLogger.shared.log(String(format: "[LAG AUX2] setValue Feedback=%.2f ms (val=%.1f)", execMs, knobValue))
        }
    }

    // MARK: - MIDI Output e LED

    private func setupMIDIOutput() {
        if midiOutputPort == 0 {
            let status = MIDIOutputPortCreate(
                midiClient,
                "LiveStemPlayerOutput" as CFString,
                &midiOutputPort
            )

            guard status == noErr else {
                print("[MIDI ERROR] Output port: \(status)")
                return
            }
        }

        refreshMIDIDestination()
    }

    private func refreshMIDIDestination() {
        guard midiOutputPort != 0 else { return }

        let destinationCount = MIDIGetNumberOfDestinations()
        var foundDestination: MIDIEndpointRef = 0
        var foundName = ""

        for index in 0..<destinationCount {
            let destination = MIDIGetDestination(index)

            var nameRef: Unmanaged<CFString>?

            MIDIObjectGetStringProperty(
                destination,
                kMIDIPropertyDisplayName,
                &nameRef
            )

            let name = (nameRef?.takeRetainedValue() as String?) ?? ""

            if name.localizedCaseInsensitiveContains("Launch Control XL") {
                foundDestination = destination
                foundName = name
                break
            }
        }

        if foundDestination != 0 {
            let changed = (midiDestination != foundDestination)
            midiDestination = foundDestination
            if changed {
                print("[MIDI OUT] Connesso a: \(foundName)")
                if launchControlLEDTemplate < 0 {
                    print("[MIDI OUT] Nessun template LED scelto: LED non aggiornati (sceglilo nella GUI)")
                }
                syncAllChannelLEDs()
            }
        } else {
            if midiDestination != 0 {
                print("[MIDI OUT] Launch Control XL disconnesso")
            } else {
                print("[MIDI OUT] Launch Control XL non trovato")
            }
            midiDestination = 0
        }
    }

    private func sendLED(index: UInt8, value: UInt8) {
        guard (0..<16).contains(launchControlLEDTemplate) else { return }
        let template = UInt8(launchControlLEDTemplate)
        if Diagnostics.isEnabled {
            let ready = (midiOutputPort != 0 && midiDestination != 0) ? "" : " [NON INVIATO: porta/destinazione assente]"
            print("[MIDI OUT] LED \(index)=\(value) -> template \(template)\(ready)")
        }
        sendSysEx([
            0xF0, 0x00, 0x20, 0x29,
            0x02, 0x11, 0x78,
            template,
            index,
            value,
            0xF7
        ], logLabel: "LED \(index)")
    }

    private func sendSysEx(_ bytes: [UInt8], logLabel: String = "SysEx") {
        let port = midiOutputPort
        let destination = midiDestination
        guard port != 0, destination != 0 else {
            return
        }

        midiOutputQueue.async {
            var packetList = MIDIPacketList()
            let packet = MIDIPacketListInit(&packetList)

            bytes.withUnsafeBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else {
                    return
                }

                MIDIPacketListAdd(
                    &packetList,
                    MemoryLayout<MIDIPacketList>.size,
                    packet,
                    0,
                    bytes.count,
                    baseAddress
                )
            }

            let status = MIDISend(
                port,
                destination,
                &packetList
            )

            if status != noErr {
                print("[MIDI ERROR] \(logLabel): \(status)")
            }

            // Piccola pausa tra un SysEx e l'altro (sulla coda MIDI dedicata)
            // per non mandarli a raffica al controller, es. i 22 LED all'avvio.
            usleep(Self.sysExSpacingMicroseconds)
        }
    }

    private static let sysExSpacingMicroseconds: useconds_t = 1_500

    private func updateChannelLEDs(_ channel: AudioChannelStrip) {
        updateMuteLED(
            channel,
            isMuted: channel.isMuted
        )

        updateFXLED(
            channel,
            isInsertActive: channel.isInsertActive
        )
    }

    private func updateMuteLED(
        _ channel: AudioChannelStrip,
        isMuted: Bool
    ) {
        let index = UInt8(24 + channel.index)
        sendLED(
            index: index,
            value: isMuted ? 12 : 60
        )
    }

    private func updateFXLED(
        _ channel: AudioChannelStrip,
        isInsertActive: Bool
    ) {
        let index = UInt8(32 + channel.index)
        sendLED(
            index: index,
            value: isInsertActive ? 63 : 12
        )
    }

    /// LED del tasto Record Arm: acceso mentre si registra.
    private func updateRecordLED(isRecording: Bool) {
        sendLED(index: 43, value: isRecording ? 63 : 12)
    }

    private func updateTransportLEDs() {
        updateRecordLED(isRecording: sessionRecorder.isRecording)
        sendLED(index: 40, value: loadedPackURL != nil ? 15 : 13)
        sendLED(index: 42, value: 63)
        sendLED(index: 44, value: setlistPacks.isEmpty ? 12 : 13)
        sendLED(index: 45, value: setlistPacks.isEmpty ? 12 : 13)
        sendLED(index: 46, value: isPlaying ? 13 : 12)
        sendLED(index: 47, value: isPlaying ? 15 : 13)
    }

    private func syncAllChannelLEDs() {
        for channel in channels {
            updateChannelLEDs(channel)
        }
        updateTransportLEDs()
    }
}