import Foundation

enum MixerOperatingMode: String, Codable, CaseIterable {
    case prepare = "prepare"
    case liveSet = "liveSet"

    var displayName: String {
        switch self {
        case .prepare:
            return "Prepare"
        case .liveSet:
            return "Live-Set"
        }
    }
}

struct ChannelEQSettings: Codable {
    var gainDB: Float = 0.0
    var lowGainDB: Float = 0.0
    var midGainDB: Float = 0.0
    var highGainDB: Float = 0.0
    var isEQEnabled: Bool? = nil
    var lowFreqHz: Float? = nil
    var lowBandwidth: Float? = nil
    var lfBell: Bool? = nil
    var lmfGainDB: Float? = nil
    var lmfFreqHz: Float? = nil
    var lmfQ: Float? = nil
    var hmfGainDB: Float? = nil
    var hmfFreqHz: Float? = nil
    var hmfQ: Float? = nil
    var midFreqHz: Float? = nil
    var midBandwidth: Float? = nil
    var highFreqHz: Float? = nil
    var highBandwidth: Float? = nil
    var hfBell: Bool? = nil
    var hpEnabled: Bool? = nil
    var hpFreqHz: Float? = nil
    var lpEnabled: Bool? = nil
    var lpFreqHz: Float? = nil
    var isPreInsertActive: Bool? = nil
    var trackShiftBeats: Int = 0
    var isLooping: Bool = false
    var isInsertActive: Bool? = nil
    var aux1Send: Double? = nil
    var aux2Send: Double? = nil
    /// Pan del canale: -100 = tutto a sinistra, 0 = centro, +100 = tutto a destra.
    /// nil = centro / metadata precedente al pan.
    var pan: Float? = nil

    init(
        gainDB: Float = 0.0,
        lowGainDB: Float = 0.0,
        midGainDB: Float = 0.0,
        highGainDB: Float = 0.0,
        isEQEnabled: Bool? = nil,
        lowFreqHz: Float? = nil,
        lowBandwidth: Float? = nil,
        lfBell: Bool? = nil,
        lmfGainDB: Float? = nil,
        lmfFreqHz: Float? = nil,
        lmfQ: Float? = nil,
        hmfGainDB: Float? = nil,
        hmfFreqHz: Float? = nil,
        hmfQ: Float? = nil,
        midFreqHz: Float? = nil,
        midBandwidth: Float? = nil,
        highFreqHz: Float? = nil,
        highBandwidth: Float? = nil,
        hfBell: Bool? = nil,
        hpEnabled: Bool? = nil,
        hpFreqHz: Float? = nil,
        lpEnabled: Bool? = nil,
        lpFreqHz: Float? = nil,
        isPreInsertActive: Bool? = nil,
        trackShiftBeats: Int = 0,
        isLooping: Bool = false,
        isInsertActive: Bool? = nil,
        aux1Send: Double? = nil,
        aux2Send: Double? = nil,
        pan: Float? = nil
    ) {
        self.gainDB = gainDB
        self.lowGainDB = lowGainDB
        self.midGainDB = midGainDB
        self.highGainDB = highGainDB
        self.isEQEnabled = isEQEnabled
        self.lowFreqHz = lowFreqHz
        self.lowBandwidth = lowBandwidth
        self.lfBell = lfBell
        self.lmfGainDB = lmfGainDB
        self.lmfFreqHz = lmfFreqHz
        self.lmfQ = lmfQ
        self.hmfGainDB = hmfGainDB
        self.hmfFreqHz = hmfFreqHz
        self.hmfQ = hmfQ
        self.midFreqHz = midFreqHz
        self.midBandwidth = midBandwidth
        self.highFreqHz = highFreqHz
        self.highBandwidth = highBandwidth
        self.hfBell = hfBell
        self.hpEnabled = hpEnabled
        self.hpFreqHz = hpFreqHz
        self.lpEnabled = lpEnabled
        self.lpFreqHz = lpFreqHz
        self.isPreInsertActive = isPreInsertActive
        self.trackShiftBeats = trackShiftBeats
        self.isLooping = isLooping
        self.isInsertActive = isInsertActive
        self.aux1Send = aux1Send
        self.aux2Send = aux2Send
        self.pan = pan
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        gainDB = try container.decodeIfPresent(Float.self, forKey: .gainDB) ?? 0.0
        lowGainDB = try container.decodeIfPresent(Float.self, forKey: .lowGainDB) ?? 0.0
        midGainDB = try container.decodeIfPresent(Float.self, forKey: .midGainDB) ?? 0.0
        highGainDB = try container.decodeIfPresent(Float.self, forKey: .highGainDB) ?? 0.0
        isEQEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEQEnabled)
        lowFreqHz = try container.decodeIfPresent(Float.self, forKey: .lowFreqHz)
        lowBandwidth = try container.decodeIfPresent(Float.self, forKey: .lowBandwidth)
        lfBell = try container.decodeIfPresent(Bool.self, forKey: .lfBell)
        lmfGainDB = try container.decodeIfPresent(Float.self, forKey: .lmfGainDB)
        lmfFreqHz = try container.decodeIfPresent(Float.self, forKey: .lmfFreqHz)
        lmfQ = try container.decodeIfPresent(Float.self, forKey: .lmfQ)
        hmfGainDB = try container.decodeIfPresent(Float.self, forKey: .hmfGainDB)
        hmfFreqHz = try container.decodeIfPresent(Float.self, forKey: .hmfFreqHz)
        hmfQ = try container.decodeIfPresent(Float.self, forKey: .hmfQ)
        midFreqHz = try container.decodeIfPresent(Float.self, forKey: .midFreqHz)
        midBandwidth = try container.decodeIfPresent(Float.self, forKey: .midBandwidth)
        highFreqHz = try container.decodeIfPresent(Float.self, forKey: .highFreqHz)
        highBandwidth = try container.decodeIfPresent(Float.self, forKey: .highBandwidth)
        hfBell = try container.decodeIfPresent(Bool.self, forKey: .hfBell)
        hpEnabled = try container.decodeIfPresent(Bool.self, forKey: .hpEnabled)
        hpFreqHz = try container.decodeIfPresent(Float.self, forKey: .hpFreqHz)
        lpEnabled = try container.decodeIfPresent(Bool.self, forKey: .lpEnabled)
        lpFreqHz = try container.decodeIfPresent(Float.self, forKey: .lpFreqHz)
        isPreInsertActive = try container.decodeIfPresent(Bool.self, forKey: .isPreInsertActive)
        trackShiftBeats = try container.decodeIfPresent(Int.self, forKey: .trackShiftBeats) ?? 0
        isLooping = try container.decodeIfPresent(Bool.self, forKey: .isLooping) ?? false
        isInsertActive = try container.decodeIfPresent(Bool.self, forKey: .isInsertActive)
        aux1Send = try container.decodeIfPresent(Double.self, forKey: .aux1Send)
        aux2Send = try container.decodeIfPresent(Double.self, forKey: .aux2Send)
        pan = try container.decodeIfPresent(Float.self, forKey: .pan)
    }
}

/// Curva dei fader di canale: come la posizione (0-1) diventa volume.
/// Gli estremi sono uguali in tutte: 0 = silenzio, 1 = volume pieno.
enum FaderCurve: String, CaseIterable {
    /// Da mixer: meta' corsa = -12 dB.
    case gradual
    /// Da cut: il suono entra subito, meta' corsa = -2,5 dB.
    case fast

    var displayName: String {
        switch self {
        case .gradual: return "Graduale"
        case .fast: return "Rapida"
        }
    }

    func gain(at position: Float) -> Float {
        let x = min(1.0, max(0.0, position))
        switch self {
        case .gradual: return x * x
        case .fast: return 1.0 - (1.0 - x) * (1.0 - x)
        }
    }
}

/// Punto di misura dei meter di canale.
/// PRE: segnale appena entra nella strip (uscita player / ritorno AUX).
/// POST: dopo Gain + EQ + Pre-Insert + Insert Pad FX (pre-fader).
enum MeterTapPoint: String, CaseIterable {
    case pre
    case post

    var displayName: String {
        switch self {
        case .pre: return "PRE"
        case .post: return "POST"
        }
    }
}

struct AudioComponentDescriptorData: Codable, Equatable {
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
}

struct FXSlotConfiguration: Codable, Equatable {
    var builtInEffectRawValue: String
    var pluginName: String?
    var componentDescription: AudioComponentDescriptorData?
    var fullStateData: Data?
    var builtInParameters: [String: Float]? = nil
    /// Valori correnti del parameterTree AU (chiave = indirizzo parametro come stringa).
    /// Salvati in aggiunta a `fullStateData`: alcuni plugin non includono (o non
    /// ripristinano) i parametri nel ClassInfo/fullState, quindi vengono riapplicati
    /// esplicitamente dopo lo stato completo.
    var parameterValues: [String: Float]? = nil

    init(
        builtInEffectRawValue: String,
        pluginName: String?,
        componentDescription: AudioComponentDescriptorData?,
        fullStateData: Data?,
        builtInParameters: [String: Float]? = nil,
        parameterValues: [String: Float]? = nil
    ) {
        self.builtInEffectRawValue = builtInEffectRawValue
        self.pluginName = pluginName
        self.componentDescription = componentDescription
        self.fullStateData = fullStateData
        self.builtInParameters = builtInParameters
        self.parameterValues = parameterValues
    }
}

struct StemPackMetadata: Codable {
    var packName: String
    var bpm: Double
    var isBPMVerified: Bool?
    var channelSettings: [ChannelEQSettings]
    var aux1FX: FXSlotConfiguration?
    var aux2FX: FXSlotConfiguration?
    var padFX: FXSlotConfiguration?
    var channelPreInsertFX: [FXSlotConfiguration?]?
    var channelInsertFX: [FXSlotConfiguration?]?
    var masterFX: FXSlotConfiguration?
    var leadingTrimSeconds: Double?

    init(
        packName: String,
        bpm: Double = 120.0,
        isBPMVerified: Bool? = nil,
        channelSettings: [ChannelEQSettings] = [],
        aux1FX: FXSlotConfiguration? = nil,
        aux2FX: FXSlotConfiguration? = nil,
        padFX: FXSlotConfiguration? = nil,
        channelPreInsertFX: [FXSlotConfiguration?]? = nil,
        channelInsertFX: [FXSlotConfiguration?]? = nil,
        masterFX: FXSlotConfiguration? = nil,
        leadingTrimSeconds: Double? = nil
    ) {
        self.packName = packName
        self.bpm = bpm
        self.isBPMVerified = isBPMVerified
        self.channelSettings = channelSettings
        self.aux1FX = aux1FX
        self.aux2FX = aux2FX
        self.padFX = padFX
        self.channelPreInsertFX = channelPreInsertFX
        self.channelInsertFX = channelInsertFX
        self.masterFX = masterFX
        self.leadingTrimSeconds = leadingTrimSeconds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        packName = try container.decode(String.self, forKey: .packName)
        bpm = try container.decodeIfPresent(Double.self, forKey: .bpm) ?? 120.0
        isBPMVerified = try container.decodeIfPresent(Bool.self, forKey: .isBPMVerified)
        channelSettings = try container.decodeIfPresent([ChannelEQSettings].self, forKey: .channelSettings) ?? []
        aux1FX = try container.decodeIfPresent(FXSlotConfiguration.self, forKey: .aux1FX)
        aux2FX = try container.decodeIfPresent(FXSlotConfiguration.self, forKey: .aux2FX)
        padFX = try container.decodeIfPresent(FXSlotConfiguration.self, forKey: .padFX)
        channelPreInsertFX = try container.decodeIfPresent([FXSlotConfiguration?].self, forKey: .channelPreInsertFX)
        channelInsertFX = try container.decodeIfPresent([FXSlotConfiguration?].self, forKey: .channelInsertFX)
        masterFX = try container.decodeIfPresent(FXSlotConfiguration.self, forKey: .masterFX)
        leadingTrimSeconds = try container.decodeIfPresent(Double.self, forKey: .leadingTrimSeconds)
    }

    var hasSavedConfig: Bool {
        let hasPreInserts = channelPreInsertFX?.contains(where: { $0 != nil }) ?? false
        let hasChannelInserts = channelInsertFX?.contains(where: { $0 != nil }) ?? false
        let hasTrim = (leadingTrimSeconds ?? 0.0) > 0.0
        return !channelSettings.isEmpty || aux1FX != nil || aux2FX != nil || padFX != nil || masterFX != nil || hasPreInserts || hasChannelInserts || hasTrim
    }
}

struct StemPackItem: Identifiable {
    let id = UUID()
    let folderURL: URL
    var metadata: StemPackMetadata
    var hasFrozenAudio: Bool = false

    /// Nome della cartella: e' cosi' che le scalette indicano il pack.
    var folderName: String { folderURL.lastPathComponent }
}

struct FrozenEQSignature: Codable, Equatable {
    var isEQEnabled: Bool
    var lfGainDB: Float
    var lfFreqHz: Float
    var lfBell: Bool
    var lmfGainDB: Float
    var lmfFreqHz: Float
    var lmfQ: Float
    var hmfGainDB: Float
    var hmfFreqHz: Float
    var hmfQ: Float
    var hfGainDB: Float
    var hfFreqHz: Float
    var hfBell: Bool
    /// Gain del canale (dB) incluso nel freeze. nil = 0 dB / manifest precedente al gain nel freeze.
    var gainDB: Float? = nil
}

struct FrozenChannelSignature: Codable, Equatable {
    var channelIndex: Int
    var stemFileName: String
    var sourceFileSize: UInt64
    var sourceModificationTimestamp: TimeInterval
    var isPreInsertActive: Bool
    var preInsertConfig: FXSlotConfiguration?
    var eqSnapshot: FrozenEQSignature? = nil
}

struct FrozenPackManifest: Codable {
    var channels: [FrozenChannelSignature]
}