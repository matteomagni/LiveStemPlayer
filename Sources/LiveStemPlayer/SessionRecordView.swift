import SwiftUI
import AppKit
import Combine

/// Tasto REC con tempo trascorso e, a registrazione finita, link al file.
struct RecordButton: View {
    @ObservedObject var recorder: SessionRecorder
    let showsLastRecording: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    if recorder.isRecording {
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 8, height: 8)
                        SessionRecordTimeView(recorder: recorder)
                    } else {
                        Circle()
                            .fill(Theme.red)
                            .frame(width: 9, height: 9)
                        Text("Rec")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.text)
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(recorder.isRecording ? Color.red : Theme.control)
                .cornerRadius(6)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            if showsLastRecording && !recorder.isRecording && recorder.lastRecordingURL != nil {
                FlatButton(title: "Mostra file", horizontalPadding: 8, fontSize: 11, textColor: Theme.blue) {
                    if let url = self.recorder.lastRecordingURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }
        }
        .fixedSize()
    }
}

/// Errore di registrazione, sotto il titolo del brano.
struct RecordErrorText: View {
    @ObservedObject var recorder: SessionRecorder

    var body: some View {
        Group {
            if recorder.errorMessage != nil {
                Text(recorder.errorMessage ?? "")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(Theme.red)
                    .lineLimit(1)
            }
        }
    }
}

/// Contatore isolato: a ogni tick si ridisegna solo questo testo.
private struct SessionRecordTimeView: View {
    let recorder: SessionRecorder
    @State private var text: String = "00:00"

    private static let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .foregroundColor(.white)
            .onAppear(perform: refresh)
            .onReceive(Self.ticker) { _ in
                self.refresh()
            }
    }

    private func refresh() {
        guard let start = recorder.startDate else { return }
        let total = max(0, Int(Date().timeIntervalSince(start)))
        let newText = total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
        if newText != text {
            text = newText
        }
    }
}

// MARK: - Settings

/// Sezione "Registrazioni" dei Settings: cartella, qualità, tempo disponibile.
struct SessionRecordingSettingsView: View {
    @ObservedObject var recorder: SessionRecorder
    @State private var spaceText: String = ""

    private static let ticker = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Registrazioni")
                .font(.system(size: 12, weight: .bold))

            Text(recorder.recordingsDirectory.path)
                .font(.system(size: 11))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(6)

            HStack(spacing: 8) {
                Button("Scegli cartella...") {
                    self.pickFolder()
                }
                Button("Ripristina predefinita") {
                    self.recorder.customDirectory = nil
                    self.refreshSpace()
                }
                .disabled(recorder.customDirectory == nil)
            }

            HStack(spacing: 8) {
                Text("Qualità")
                    .font(.system(size: 11))
                Picker("", selection: formatSelection) {
                    ForEach(SessionRecordingFormat.allCases, id: \.self) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .pickerStyle(PopUpButtonPickerStyle())
                .labelsHidden()
                .frame(width: 260)
            }

            Text(spaceText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(recorder.isRecordingsDirectoryAvailable ? Color.primary : Color.red)
                .lineLimit(1)

            if recorder.isRecording {
                Text("Le modifiche valgono dalla prossima registrazione.")
                    .font(.system(size: 10))
                    .foregroundColor(Color.secondary)
            }
        }
        .onAppear(perform: refreshSpace)
        .onReceive(Self.ticker) { _ in
            self.refreshSpace()
        }
    }

    private var formatSelection: Binding<SessionRecordingFormat> {
        Binding(
            get: { self.recorder.format },
            set: { newFormat in
                self.recorder.format = newFormat
                self.refreshSpace()
            }
        )
    }

    private func refreshSpace() {
        let newText: String
        if let space = recorder.availableSpace() {
            let size = ByteCountFormatter.string(fromByteCount: space.bytes, countStyle: .file)
            newText = "Tempo disponibile: circa \(Self.duration(space.seconds)) (\(size) liberi)"
        } else if recorder.isRecordingsDirectoryAvailable {
            newText = "Spazio disponibile non leggibile"
        } else {
            newText = "Cartella non trovata: si registra in quella predefinita"
        }
        if newText != spaceText {
            spaceText = newText
        }
    }

    private static func duration(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.title = "Seleziona la cartella delle registrazioni"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if recorder.isRecordingsDirectoryAvailable {
            panel.directoryURL = recorder.recordingsDirectory
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }
        recorder.customDirectory = url
        refreshSpace()
    }
}
