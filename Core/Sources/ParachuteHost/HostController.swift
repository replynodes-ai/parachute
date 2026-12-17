import AppKit
import Combine
import Foundation
import ParachuteKit
import ParachuteProtocol

/// The menu bar app's single source of truth. Main thread only.
public final class HostController: ObservableObject {
    public static let identityLabel = "com.replynodes.parachute.host-identity"

    @Published public private(set) var statusText = "Starting…"
    @Published public private(set) var devices: [PairedDevice] = []
    @Published public private(set) var connectedDevice: String?
    @Published public private(set) var lastSessionNote: String?
    @Published public private(set) var pairingURL: URL?
    @Published public private(set) var pairingExpiresAt: Date?
    @Published public private(set) var isAway = false
    @Published public private(set) var hasScreenRecording = Permissions.screenRecording
    @Published public private(set) var hasAccessibility = Permissions.accessibility
    @Published public private(set) var fingerprintHex = ""
    @Published public private(set) var port: UInt16?

    private var server: HostServer?
    private let away = AwayMode()
    private var store: PairingStore?
    private var activationObserver: Any?
    private static let relaunchPendingKey = "relaunchAfterScreenRecordingGrant"

    public init() {}

    public func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        refreshPermissions()
        observeActivation()

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Parachute", isDirectory: true)
        let store = PairingStore(directory: support)
        self.store = store
        devices = store.all

        let identity: TLSIdentity
        do {
            identity = try TLSIdentityStore.loadOrCreate(label: Self.identityLabel, commonName: "Parachute Mac")
        } catch {
            statusText = "Keychain error: \(error)"
            return
        }
        fingerprintHex = Fingerprint.hex(identity.fingerprint)

        let server = HostServer(identity: identity, store: store)
        server.onEvent = { [weak self] event in self?.handle(event) }
        self.server = server
        server.start()

        away.onPhysicalInput = { [weak self] in
            guard let self else { return }
            self.isAway = false
            self.server?.setAway(false)
            self.server?.endSession(reason: "Someone is using the Mac")
        }
    }

    public func stop() {
        away.setOn(false)
        server?.stop()
    }

    // MARK: - Pairing

    public func openPairing() {
        server?.openPairing { link in
            DispatchQueue.main.async {
                self.pairingURL = link?.url()
                self.pairingExpiresAt = link == nil ? nil : Date().addingTimeInterval(5 * 60)
                if link == nil { self.statusText = "Not listening yet; try again in a moment" }
            }
        }
    }

    public func closePairing() {
        server?.closePairing()
        pairingURL = nil
        pairingExpiresAt = nil
    }

    public func revoke(_ device: PairedDevice) {
        server?.revoke(fingerprintHex: device.fingerprintHex)
        devices.removeAll { $0.id == device.id }
    }

    // MARK: - Away mode

    public func setAway(_ on: Bool) {
        away.setOn(on)
        isAway = away.isOn
        server?.setAway(away.isOn)
    }

    // MARK: - Permissions

    public func refreshPermissions() {
        hasScreenRecording = Permissions.screenRecording
        hasAccessibility = Permissions.accessibility
    }

    public func requestScreenRecording() {
        UserDefaults.standard.set(true, forKey: Self.relaunchPendingKey)
        Permissions.requestScreenRecording()
    }

    public func requestAccessibility() {
        Permissions.requestAccessibility()
    }

    public func relaunch() {
        UserDefaults.standard.set(false, forKey: Self.relaunchPendingKey)
        Permissions.relaunch()
    }

    /// When the user comes back from System Settings after granting Screen Recording,
    /// relaunch once automatically (macOS applies that grant only to a new process).
    private func observeActivation() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.refreshPermissions()
            if UserDefaults.standard.bool(forKey: Self.relaunchPendingKey), !self.hasScreenRecording {
                self.relaunch()
            }
        }
        if hasScreenRecording {
            UserDefaults.standard.set(false, forKey: Self.relaunchPendingKey)
        }
    }

    // MARK: - Events

    private func handle(_ event: HostEvent) {
        switch event {
        case .listening(let port):
            self.port = port
            statusText = connectedDevice == nil ? "Ready" : "Connected"
        case .failed(let message):
            statusText = message
        case .paired:
            devices = store?.all ?? []
        case .pairingClosed:
            pairingURL = nil
            pairingExpiresAt = nil
        case .sessionStarted(let name):
            connectedDevice = name
            statusText = "Connected"
            devices = store?.all ?? []
        case .sessionEnded(_, let reason):
            connectedDevice = nil
            lastSessionNote = reason
            statusText = "Ready"
        }
    }
}
