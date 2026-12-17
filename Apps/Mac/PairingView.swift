import AppKit
import CoreImage.CIFilterBuiltins
import ParachuteHost
import SwiftUI

struct PairingView: View {
    @ObservedObject var host: HostController
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 16) {
            Text("Scan with your iPhone Camera").font(.title3.bold())

            if let url = host.pairingURL, let image = Self.qrImage(url.absoluteString) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 240, height: 240)
                    .accessibilityLabel("Pairing QR code")
                if let expires = host.pairingExpiresAt {
                    let remaining = max(0, Int(expires.timeIntervalSince(now)))
                    Text("Expires in \(remaining / 60):\(String(format: "%02d", remaining % 60)). Works once.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                #if DEBUG
                // For the command-line probe during development. Never ship this:
                // the link contains the one-time pairing secret.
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

            Button("Done") {
                host.closePairing()
                dismissWindow(id: "pair")
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 320)
        .onReceive(tick) { date in
            now = date
            if let expires = host.pairingExpiresAt, date > expires { host.closePairing() }
        }
        .onDisappear { host.closePairing() }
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
