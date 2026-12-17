import AppKit
import ParachuteHost
import SwiftUI

struct MenuContent: View {
    @ObservedObject var host: HostController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !host.hasScreenRecording || !host.hasAccessibility {
                permissions
                Divider()
            }

            awayMode
            Divider()
            devices
            Divider()

            HStack {
                Button("Add iPhone…") {
                    host.openPairing()
                    openWindow(id: "pair")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { host.refreshPermissions() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Parachute").font(.headline)
            if let device = host.connectedDevice {
                Label("\(device) is connected", systemImage: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.green)
            } else {
                Text(host.statusText).foregroundStyle(.secondary)
            }
            if let note = host.lastSessionNote, host.connectedDevice == nil {
                Text("Last session: \(note)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Permissions needed").font(.subheadline.bold())
            if !host.hasScreenRecording {
                HStack {
                    Text("Screen & System Audio Recording")
                    Spacer()
                    Button("Allow") { host.requestScreenRecording() }
                }
                Button("Allowed it? Relaunch now") { host.relaunch() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            if !host.hasAccessibility {
                HStack {
                    Text("Accessibility (taps and typing)")
                    Spacer()
                    Button("Allow") { host.requestAccessibility() }
                }
            }
        }
    }

    private var awayMode: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { host.isAway }, set: { host.setAway($0) })) {
                Text("Away mode").font(.subheadline.bold())
            }
            .toggleStyle(.switch)
            Text(host.isAway
                 ? "This Mac stays awake and unlocked, with its screen covered. Touching its keyboard or mouse turns Away mode off and sleeps the display."
                 : "Turn on before you leave so you can reach this Mac from your iPhone. A locked Mac can't be reached.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paired iPhones").font(.subheadline.bold())
            if host.devices.isEmpty {
                Text("None yet").foregroundStyle(.secondary)
            }
            ForEach(host.devices) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name)
                        if let seen = device.lastSeen {
                            Text("Last used \(seen.formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Remove") { host.revoke(device) }
                }
            }
        }
    }
}
