import Foundation
import SwiftUI
import AppKit

class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let backend = LiveStemBackend()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let contentView = ContentView(backend: backend)
        
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 755),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.center()
        window.title = "Live Stem Player & Mixer (macOS)"
        // La grafica e' disegnata solo per lo sfondo scuro.
        window.appearance = NSAppearance(named: .darkAqua)
        // L'NSHostingView NON e' il contentView della finestra: altrimenti
        // SwiftUI ricalcola min/max della finestra (layout completo extra)
        // a ogni aggiornamento (updateWindowContentSizeExtremaIfNecessary).
        let hostingView = NSHostingView(rootView: contentView)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 755))
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = container.bounds
        container.addSubview(hostingView)
        window.contentView = container
        window.contentMinSize = NSSize(width: 1240, height: 700)
        window.makeKeyAndOrderFront(nil)
        
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard backend.stemSeparator.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Separazione in stem in corso"
        alert.informativeText = "Se esci, il brano in corso e la coda vanno persi."
        alert.addButton(withTitle: "Continua a separare")
        alert.addButton(withTitle: "Esci")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        backend.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()