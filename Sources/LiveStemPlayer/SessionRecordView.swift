import SwiftUI
import AppKit
import Combine

/// Tasto REC con tempo trascorso e, a registrazione finita, link al file.
struct SessionRecordView: View {
    @ObservedObject var recorder: SessionRecorder
    let onToggle: () -> Void

    var body: some View {
        VStack(spacing: 3) {
            Button(action: onToggle) {
                HStack(spacing: 5) {
                    Text(recorder.isRecording ? "■" : "●")
                        .foregroundColor(recorder.isRecording ? Color.white : Color.red)
                    Text(recorder.isRecording ? "STOP REC" : "REC")
                        .foregroundColor(recorder.isRecording ? Color.white : Color.primary)
                    if recorder.isRecording {
                        SessionRecordTimeView(recorder: recorder)
                    }
                }
                .font(.system(size: 10.5, weight: .bold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(recorder.isRecording ? Color.red : Color.secondary.opacity(0.16))
                .cornerRadius(6)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            if recorder.errorMessage != nil {
                Text(recorder.errorMessage ?? "")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.red)
                    .lineLimit(3)
            }

            if !recorder.isRecording && recorder.lastRecordingURL != nil {
                Button(action: {
                    if let url = self.recorder.lastRecordingURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }) {
                    Text("Mostra registrazione")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(.blue)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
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
