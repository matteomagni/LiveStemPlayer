
import Foundation
import Combine
import AVFoundation
import AudioToolbox

final class AUPluginCatalog: ObservableObject {

    static let shared = AUPluginCatalog()

    @Published private(set) var components: [AVAudioUnitComponent] = []
    @Published private(set) var isScanning = false

    /// Chiavi dei plugin segnati come preferiti nella finestra di scelta FX.
    /// Salvate in UserDefaults, quindi restano tra un avvio e l'altro.
    @Published private(set) var favoriteKeys: Set<String> = []

    private static let favoritesDefaultsKey = "LiveStemPlayer.favoriteFXPlugins"

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.favoritesDefaultsKey) ?? []
        favoriteKeys = Set(saved)
    }

    // MARK: - Preferiti

    /// Chiave stabile di un Audio Unit: usa i codici tipo/sottotipo/produttore,
    /// che non cambiano se il plugin viene aggiornato o rinominato.
    static func favoriteKey(for component: AVAudioUnitComponent) -> String {
        let desc = component.audioComponentDescription
        return "au|\(desc.componentType)|\(desc.componentSubType)|\(desc.componentManufacturer)"
    }

    static func favoriteKey(forBuiltIn rawValue: String) -> String {
        return "builtin|\(rawValue)"
    }

    func isFavorite(_ key: String) -> Bool {
        return favoriteKeys.contains(key)
    }

    func toggleFavorite(_ key: String) {
        if favoriteKeys.contains(key) {
            favoriteKeys.remove(key)
        } else {
            favoriteKeys.insert(key)
        }
        UserDefaults.standard.set(
            Array(favoriteKeys).sorted(),
            forKey: Self.favoritesDefaultsKey
        )
    }

    func refresh() {
        guard !isScanning else { return }

        isScanning = true

        DispatchQueue.global(qos: .userInitiated).async {
            let description = AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )

            let foundComponents =
                AVAudioUnitComponentManager.shared()
                    .components(matching: description)
                    .sorted {
                        if $0.manufacturerName == $1.manufacturerName {
                            return $0.name.localizedCaseInsensitiveCompare(
                                $1.name
                            ) == .orderedAscending
                        }

                        return $0.manufacturerName.localizedCaseInsensitiveCompare(
                            $1.manufacturerName
                        ) == .orderedAscending
                    }

            DispatchQueue.main.async {
                self.components = foundComponents
                self.isScanning = false
            }
        }
    }
}
