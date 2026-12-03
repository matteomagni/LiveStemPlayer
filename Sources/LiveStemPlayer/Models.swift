import Foundation

struct ChannelEQSettings: Codable {
    var gainDB: Float = 0.0
    var lowGainDB: Float = 0.0
    var midGainDB: Float = 0.0
    var highGainDB: Float = 0.0
    var trackShiftBeats: Int = 0
    var isLooping: Bool = false
    var isInsertActive: Bool? = nil
    var aux1Send: Double? = nil
    var aux2Send: Double? = nil

    init(
        gainDB: Float = 0.0,
        lowGainDB: Float = 0.0,
        midGainDB: Float = 0.0,
        highGainDB: Float = 0.0,
        trackShiftBeats: Int = 0,
        isLooping: Bool = false,
        isInsertActive: Bool? = nil,
        aux1Send: Double? = nil,
        aux2Send: Double? = nil
    ) {
        self.gainDB = gainDB
        self.lowGainDB = lowGainDB
        self.midGainDB = midGainDB
        self.highGainDB = highGainDB
        self.trackShiftBeats = trackShiftBeats
        self.isLooping = isLooping
        self.isInsertActive = isInsertActive
        self.aux1Send = aux1Send
        self.aux2Send = aux2Send
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        gainDB = try container.decodeIfPresent(Float.self, forKey: .gainDB) ?? 0.0
        lowGainDB = try container.decodeIfPresent(Float.self, forKey: .lowGainDB) ?? 0.0
        midGainDB = try container.decodeIfPresent(Float.self, forKey: .midGainDB) ?? 0.0
        highGainDB = try container.decodeIfPresent(Float.self, forKey: .highGainDB) ?? 0.0
        trackShiftBeats = try container.decodeIfPresent(Int.self, forKey: .trackShiftBeats) ?? 0
        isLooping = try container.decodeIfPresent(Bool.self, forKey: .isLooping) ?? false
        isInsertActive = try container.decodeIfPresent(Bool.self, forKey: .isInsertActive)
        aux1Send = try container.decodeIfPresent(Double.self, forKey: .aux1Send)
        aux2Send = try container.decodeIfPresent(Double.self, forKey: .aux2Send)
    }
}

struct AudioComponentDescriptorData: Codable, Equatable {
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
}

struct FXSlotConfiguration: Codable {
    var builtInEffectRawValue: String
    var pluginName: String?
    var componentDescription: AudioComponentDescriptorData?
    var fullStateData: Data?
    var builtInParameters: [String: Float]? = nil

    init(
        builtInEffectRawValue: String,
        pluginName: String?,
        componentDescription: AudioComponentDescriptorData?,
        fullStateData: Data?,
        builtInParameters: [String: Float]? = nil
    ) {
        self.builtInEffectRawValue = builtInEffectRawValue
        self.pluginName = pluginName
        self.componentDescription = componentDescription
        self.fullStateData = fullStateData
        self.builtInParameters = builtInParameters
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
        channelInsertFX = try container.decodeIfPresent([FXSlotConfiguration?].self, forKey: .channelInsertFX)
        masterFX = try container.decodeIfPresent(FXSlotConfiguration.self, forKey: .masterFX)
        leadingTrimSeconds = try container.decodeIfPresent(Double.self, forKey: .leadingTrimSeconds)
    }

    var hasSavedConfig: Bool {
        let hasChannelInserts = channelInsertFX?.contains(where: { $0 != nil }) ?? false
        let hasTrim = (leadingTrimSeconds ?? 0.0) > 0.0
        return !channelSettings.isEmpty || aux1FX != nil || aux2FX != nil || padFX != nil || masterFX != nil || hasChannelInserts || hasTrim
    }
}

struct StemPackItem: Identifiable {
    let id = UUID()
    let folderURL: URL
    var metadata: StemPackMetadata
}