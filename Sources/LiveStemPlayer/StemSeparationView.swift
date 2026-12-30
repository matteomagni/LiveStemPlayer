import SwiftUI
import AppKit

/// Pulsante "Separa in stem...", avanzamento e coda.
struct StemSeparationView: View {
    @ObservedObject var separator: StemSeparator

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: pickSongs) {
                Text(separator.isBusy ? "Aggiungi brani da separare..." : "Separa in stem...")
                    .font(.system(size: 10.5, weight: .medium))
                    .frame(maxWidth: .infinity)
            }

            if separator.currentJob != nil {
                currentJobRow
            }

            ForEach(separator.queuedJobs) { job in
                HStack(spacing: 4) {
                    Text("In coda: \(job.name)")
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    self.removeButton { self.separator.removeQueued(job.id) }
                }
            }

            if separator.message != nil {
                Text(separator.message ?? "")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(separator.messageIsError ? .red : .green)
                    .lineLimit(4)
            }
        }
    }

    private var currentJobRow: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(separator.currentJob?.name ?? "")
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
                Text(separator.isPaused ? "In pausa durante il Live-Set" : separator.progressText)
                    .font(.system(size: 9.5))
                    .foregroundColor(separator.isPaused ? .orange : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            removeButton { self.separator.cancelCurrent() }
        }
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("✕")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundColor(.secondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func pickSongs() {
        if separator.baseFolder == nil && !pickBaseFolder() { return }

        let panel = NSOpenPanel()
        panel.title = "Separa in stem: scegli uno o più brani"
        panel.prompt = "Separa"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedFileTypes = StemSeparator.songExtensions
        guard panel.runModal() == .OK else { return }
        separator.enqueue(panel.urls)
    }

    /// Chiede dove sono Python e modello quando non sono in ~/LiveStemSeparation.
    private func pickBaseFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Dove si trova la cartella LiveStemSeparation?"
        panel.message = "Scegli la cartella LiveStemSeparation (quella con \"venv\" e \"models\"). "
            + "Se non ce l'hai, lancia prima Tools/installa_separazione.sh."
        panel.prompt = "Usa questa"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        if separator.setBaseFolder(url) { return true }

        let alert = NSAlert()
        alert.messageText = "Cartella non valida"
        alert.informativeText = "In \(url.lastPathComponent) mancano \"venv\" o il modello BS-RoFormer."
        alert.runModal()
        return false
    }
}
