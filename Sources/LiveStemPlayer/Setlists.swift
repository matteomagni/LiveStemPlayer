import Foundation

/// Una scaletta: un nome e i suoi stempack, in ordine.
/// I pack sono indicati col nome della cartella dentro StemPacks.
struct Setlist: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var name: String
    var packs: [String]
}

/// Tutte le scalette di una cartella StemPacks (file `scalette.json`).
/// C'e' sempre almeno una scaletta e una e' sempre quella attiva.
struct SetlistLibrary: Codable, Equatable {
    static let defaultName = "Scaletta 1"

    private(set) var activeID: String
    private(set) var setlists: [Setlist]
    /// Cartelle viste all'ultima scansione: quelle nuove entrano da sole
    /// nella scaletta attiva, quelle tolte a mano invece non ritornano.
    private(set) var knownPacks: [String]

    /// Prima scaletta: la playlist unica usata finora.
    init(packs: [String]) {
        let first = Setlist(name: Self.defaultName, packs: packs)
        activeID = first.id
        setlists = [first]
        knownPacks = packs
    }

    var active: Setlist {
        setlists[activeIndex]
    }

    private var activeIndex: Int {
        setlists.firstIndex { $0.id == activeID } ?? 0
    }

    /// Falso se il file e' stato svuotato a mano: senza scalette non e' usabile.
    var isUsable: Bool {
        !setlists.isEmpty
    }

    // MARK: Scalette

    mutating func select(id: String) {
        guard setlists.contains(where: { $0.id == id }) else { return }
        activeID = id
    }

    /// Crea una scaletta e la rende attiva.
    mutating func create(name: String, packs: [String] = []) {
        let new = Setlist(name: uniqueName(name), packs: packs)
        setlists.append(new)
        activeID = new.id
    }

    mutating func renameActive(to name: String) {
        let index = activeIndex
        setlists[index].name = uniqueName(name, excluding: setlists[index].id)
    }

    /// Elimina la scaletta attiva (mai l'ultima rimasta) e passa a quella vicina.
    mutating func deleteActive() {
        guard setlists.count > 1 else { return }
        let index = activeIndex
        setlists.remove(at: index)
        activeID = setlists[min(index, setlists.count - 1)].id
    }

    /// "Nome", "Nome 2", "Nome 3"...
    func uniqueName(_ name: String, excluding id: String? = nil) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Scaletta" : trimmed
        let used = Set(setlists.filter { $0.id != id }.map { $0.name.lowercased() })
        var candidate = base
        var suffix = 2
        while used.contains(candidate.lowercased()) {
            candidate = "\(base) \(suffix)"
            suffix += 1
        }
        return candidate
    }

    // MARK: Brani della scaletta attiva

    mutating func add(_ pack: String) {
        let index = activeIndex
        guard !setlists[index].packs.contains(pack) else { return }
        setlists[index].packs.append(pack)
    }

    mutating func remove(_ pack: String) {
        setlists[activeIndex].packs.removeAll { $0 == pack }
    }

    /// Nuovo ordine dei brani visibili. Quelli non trovati sul disco
    /// (per esempio cartelle spostate) restano al loro posto.
    mutating func reorder(visible newOrder: [String]) {
        let index = activeIndex
        let visible = Set(newOrder)
        guard setlists[index].packs.filter({ visible.contains($0) }).count == newOrder.count else { return }
        var next = newOrder.makeIterator()
        setlists[index].packs = setlists[index].packs.map { name in
            visible.contains(name) ? (next.next() ?? name) : name
        }
    }

    /// Aggiorna le cartelle presenti sul disco; le nuove vanno in fondo
    /// alla scaletta attiva.
    mutating func sync(foldersOnDisk: [String]) {
        let known = Set(knownPacks)
        for folder in foldersOnDisk where !known.contains(folder) {
            add(folder)
        }
        knownPacks = foldersOnDisk
    }

    // MARK: File

    static func load(from url: URL) -> SetlistLibrary? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SetlistLibrary.self, from: data),
              decoded.isUsable else {
            return nil
        }
        return decoded
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
