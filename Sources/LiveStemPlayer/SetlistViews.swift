import SwiftUI
import AppKit

/// Nome della scaletta attiva, con il menu per cambiarla e gestirle.
struct SetlistMenu: View {
    @ObservedObject var backend: LiveStemBackend

    private var setlists: [Setlist] {
        backend.setlistLibrary?.setlists ?? []
    }

    private var active: Setlist? {
        backend.setlistLibrary?.active
    }

    var body: some View {
        MenuButton(label: label) {
            ForEach(setlists) { setlist in
                Button(action: { self.backend.selectSetlist(id: setlist.id) }) {
                    Text((setlist.id == self.active?.id ? "✓ " : "    ") + setlist.name)
                }
            }

            Divider()

            Button(action: { self.afterMenuCloses(self.create) }) {
                Text("Nuova scaletta...")
            }
            Button(action: { self.afterMenuCloses(self.duplicate) }) {
                Text("Duplica...")
            }
            Button(action: { self.afterMenuCloses(self.rename) }) {
                Text("Rinomina...")
            }
            Button(action: { self.afterMenuCloses(self.delete) }) {
                Text("Elimina...")
            }
            .disabled(setlists.count < 2)
        }
        .menuButtonStyle(BorderlessButtonMenuButtonStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 24)
        .background(Theme.control)
        .cornerRadius(6)
        .disabled(active == nil)
    }

    private var label: some View {
        Text(active?.name ?? "Scaletta")
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// I pannelli modali si aprono al giro successivo, a menu gia' chiuso.
    private func afterMenuCloses(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

    private func create() {
        guard let name = SetlistPrompt.askName(
            title: "Nuova scaletta",
            info: "Parte vuota: i brani si aggiungono da \"+ Brano\".",
            initial: backend.setlistLibrary?.uniqueName("Scaletta \(setlists.count + 1)") ?? "",
            confirm: "Crea"
        ) else { return }
        backend.createSetlist(named: name)
    }

    private func duplicate() {
        guard let active = active, let name = SetlistPrompt.askName(
            title: "Duplica \"\(active.name)\"",
            info: "La copia ha gli stessi brani nello stesso ordine.",
            initial: "\(active.name) copia",
            confirm: "Duplica"
        ) else { return }
        backend.duplicateActiveSetlist(named: name)
    }

    private func rename() {
        guard let active = active, let name = SetlistPrompt.askName(
            title: "Rinomina scaletta",
            info: "",
            initial: active.name,
            confirm: "Rinomina"
        ) else { return }
        backend.renameActiveSetlist(to: name)
    }

    private func delete() {
        guard let active = active,
              SetlistPrompt.confirmDelete(name: active.name) else { return }
        backend.deleteActiveSetlist()
    }
}

enum SetlistPrompt {
    /// nil se annullato o se il nome e' vuoto.
    static func askName(title: String, info: String, initial: String, confirm: String) -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = initial

        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.accessoryView = field
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Annulla")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func confirmDelete(name: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Eliminare la scaletta \"\(name)\"?"
        alert.informativeText = "Gli stempack restano sul disco e nelle altre scalette."
        alert.addButton(withTitle: "Elimina")
        alert.addButton(withTitle: "Annulla")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Elenco di tutti gli stempack: la spunta dice se sono nella scaletta attiva.
struct SetlistPackPickerView: View {
    @ObservedObject var backend: LiveStemBackend
    @Environment(\.presentationMode) var presentationMode

    var body: some View {
        let inSetlist = Set(backend.setlistPacks.map { $0.folderName })

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Brani in \"\(backend.setlistLibrary?.active.name ?? "")\"")
                    .font(.system(size: 14, weight: .bold))
                    .lineLimit(1)
                Spacer()
                Button("Chiudi") {
                    self.presentationMode.wrappedValue.dismiss()
                }
            }

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(backend.availablePacks) { pack in
                        Toggle(isOn: self.membership(of: pack, in: inSetlist)) {
                            Text(pack.metadata.packName)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(width: 380, height: 460)
    }

    private func membership(of pack: StemPackItem, in inSetlist: Set<String>) -> Binding<Bool> {
        Binding(
            get: { inSetlist.contains(pack.folderName) },
            set: { isOn in
                if isOn {
                    self.backend.addPackToSetlist(named: pack.folderName)
                } else {
                    self.backend.removePackFromSetlist(named: pack.folderName)
                }
            }
        )
    }
}
