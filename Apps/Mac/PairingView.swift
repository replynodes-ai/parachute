import AppKit
import CoreImage.CIFilterBuiltins
import ParachuteHost
import SwiftUI

struct PairingView: View {
    @ObservedObject var host: HostController
    let close: () -> Void
    @State private var now = Date()
    @State private var useNativeApp = false
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 16) {
            Text("Scan with your phone's Camera").font(.title3.bold())

            Picker("", selection: $useNativeApp) {
                Text("Web app").tag(false)
                Text("iPhone app").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if useNativeApp {
                code(host.pairingURL, label: "iPhone app pairing QR code")
            } else if host.webAddress == nil {
                webSetup
            } else {
                code(host.webPairingURL, label: "Web app pairing QR code")
                Text("Opens Parachute in Safari over your Tailscale network. The phone needs Tailscale on and signed in to the same account.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button("Done") {
                host.closePairing()
                close()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 340)
        .onReceive(tick) { date in
            now = date
            if let expires = host.pairingExpiresAt, date > expires { host.closePairing() }
        }
        .onDisappear { host.closePairing() }
    }

    @ViewBuilder
    private func code(_ url: URL?, label: String) -> some View {
        if let url, let image = Self.qrImage(url.absoluteString) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 240, height: 240)
                .accessibilityLabel(label)
            if let expires = host.pairingExpiresAt {
                let remaining = max(0, Int(expires.timeIntervalSince(now)))
                Text("Expires in \(remaining / 60):\(String(format: "%02d", remaining % 60)). Works once.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            #if DEBUG
            // For development only. Never ship this: the link contains the one-time
            // pairing secret.
            Button("Copy link (debug only)") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
            .font(.caption)
            #endif
        } else {
            Text("Pairing closed.").foregroundStyle(.secondary)
            Button("New code") { host.openPairing() }
        }
    }

    private var webSetup: some View {
        VStack(spacing: 10) {
            Text("The phone web app reaches this Mac through Tailscale, which keeps it private to your own devices.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(host.isSettingUpWeb ? "Setting up…" : "Set up with Tailscale") { host.setUpPhoneWebApp() }
                .disabled(host.isSettingUpWeb)
            if let note = host.webNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Or run this in Terminal, then press the button again:")
                    .font(.caption).foregroundStyle(.secondary)
                Text(host.phoneWebAppCommand)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    static func qrImage(_ string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
