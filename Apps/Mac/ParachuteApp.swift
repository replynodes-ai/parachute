import AppKit
import ParachuteHost
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let host = HostController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        host.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        host.stop()
    }
}

@main
struct ParachuteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(host: delegate.host)
        } label: {
            MenuBarIcon(host: delegate.host)
        }
        .menuBarExtraStyle(.window)

        Window("Add iPhone", id: "pair") {
            PairingView(host: delegate.host)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

struct MenuBarIcon: View {
    @ObservedObject var host: HostController

    var body: some View {
        Image(systemName: host.connectedDevice == nil ? "iphone" : "iphone.radiowaves.left.and.right")
    }
}
