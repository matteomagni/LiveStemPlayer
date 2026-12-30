import SwiftUI
import AppKit

/// Avanzamento e coda della separazione in stem.
struct StemSeparationView: View {
    @ObservedObject var separator: StemSeparator

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if separator.currentJob != nil {
                currentJobRow
            }

            ForEach(separator.queuedJobs) { job in
                HStack(spacing: 4) {
                    Text("In coda: \(job.name)")
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.dim)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    self.removeButton { self.separator.removeQueued(job.id) }
                }
            }

            if separator.message != nil {
                Text(separator.message ?? "")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(separator.messageIsError ? Theme.red : Theme.green)
                    .lineLimit(4)
            }
        }
    }

    private var currentJobRow: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(separator.currentJob?.name ?? "")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(Int(separator.progress * 100))%")
                }
                .font(.system(size: 10.5, weight: .semibold))
                progressBar
                Text(separator.isPaused ? "In pausa durante il Live-Set" : separator.progressText)
                    .font(.system(size: 10.5))
                    .foregroundColor(separator.isPaused ? Theme.amber : Theme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            removeButton { self.separator.cancelCurrent() }
        }
    }

    // ProgressView esiste solo da macOS 11.
    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Theme.line)
                Rectangle()
                    .fill(self.separator.isPaused ? Theme.amber : Theme.blue)
                    .frame(width: geo.size.width * CGFloat(self.separator.progress))
            }
            .cornerRadius(2.5)
        }
        .frame(height: 5)
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("✕")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(Theme.dim)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

/// Scelta del brano da separare, aperta dal menu "+ Brano".
enum StemSeparationPicker {
    /// Sceglie il file, chiede il titolo e avvia (o accoda) la separazione.
    static func pickSong(for separator: StemSeparator) {
        let panel = NSOpenPanel()
        panel.title = "Separa in stem: scegli un brano"
        panel.prompt = "Scegli"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedFileTypes = StemSeparator.songExtensions
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let title = askTitle(for: url) else { return }
        separator.enqueue(url, title: title)
    }

    private static func askTitle(for url: URL) -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = url.deletingPathExtension().lastPathComponent

        let alert = NSAlert()
        alert.messageText = "Titolo dello stempack"
        alert.informativeText = "I 4 stem compariranno in scaletta con questo nome."
        alert.accessoryView = field
        alert.addButton(withTitle: "Separa")
        alert.addButton(withTitle: "Annulla")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
}
