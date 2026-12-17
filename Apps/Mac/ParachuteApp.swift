import AppKit
import ParachuteHost
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let host = HostController()
    private var pairingWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        host.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        host.stop()
    }

    /// Opens the "Add iPhone" window. Plain AppKit so it works on macOS 13
    /// (SwiftUI window helpers like dismissWindow need macOS 14+).
    func showPairing() {
        host.openPairing()
        if pairingWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 420),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Add iPhone"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PairingView(host: host) { [weak self] in
                self?.pairingWindow?.close()
            })
            window.center()
            // Closing the window (red button too) ends pairing at once.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.host.closePairing()
            }
            pairingWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        pairingWindow?.makeKeyAndOrderFront(nil)
    }
}

@main
struct ParachuteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(host: delegate.host, showPairing: { delegate.showPairing() })
        } label: {
            MenuBarIcon(host: delegate.host)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarIcon: View {
    @ObservedObject var host: HostController

    var body: some View {
        Image(systemName: host.connectedDevice == nil ? "iphone" : "iphone.radiowaves.left.and.right")
    }
}
