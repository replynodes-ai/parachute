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

    // Phone web app (served locally, published to the tailnet by `tailscale serve`).
    /// QR code target while web pairing is open: `https://<mac>.ts.net:8443/#pair=…`.
    @Published public private(set) var webPairingURL: URL?
    /// Where paired phones open the web app, once Tailscale serve is on.
    @Published public private(set) var webAddress: URL?
    /// Last message from setting up Tailscale (an error, or Tailscale's own instructions).
    @Published public private(set) var webNote: String?
    @Published public private(set) var isSettingUpWeb = false

    private var server: HostServer?
    private var web: WebServer?
    private let away = AwayMode()
    private var store: PairingStore?
    private var webStore: PairingStore?
    private var webSecret: Data?
    /// Who is connected, per transport. Only one phone controls the Mac at a time.
    private var connected: [Transport: String] = [:]
    private enum Transport { case app, web }
    private static let webEnabledKey = "phoneWebAppEnabled"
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
        let webStore = PairingStore(directory: support, fileName: "web-devices.json")
        self.webStore = webStore
        refreshDevices()

        away.onPhysicalInput = { [weak self] in
            guard let self else { return }
            self.isAway = false
            self.server?.setAway(false)
            self.web?.setAway(false)
            self.server?.endSession(reason: "Someone is using the Mac")
            self.web?.endSession(reason: "Someone is using the Mac")
        }

        // The web app needs no keychain identity, so it starts first and keeps
        // working even if the keychain step below fails.
        let web = WebServer(store: webStore)
        web.onEvent = { [weak self] event in self?.handle(event, from: .web) }
        self.web = web
        web.start()
        if UserDefaults.standard.bool(forKey: Self.webEnabledKey) {
            setUpPhoneWebApp()
        }

        let identity: TLSIdentity
        do {
            identity = try TLSIdentityStore.loadOrCreate(label: Self.identityLabel, commonName: "Parachute Mac")
        } catch {
            statusText = "Keychain error: \(error). The phone web app still works."
            return
        }
        fingerprintHex = Fingerprint.hex(identity.fingerprint)

        let server = HostServer(identity: identity, store: store)
        server.onEvent = { [weak self] event in self?.handle(event, from: .app) }
        self.server = server
        server.start()
    }

    public func stop() {
        away.setOn(false)
        server?.stop()
        web?.stop()
    }

    // MARK: - Phone web app

    /// Publishes the phone web app to this Mac's tailnet with `tailscale serve`.
    public func setUpPhoneWebApp() {
        guard !isSettingUpWeb, let port = web?.port else { return }
        isSettingUpWeb = true
        webNote = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = TailscaleServe.enable(localPort: port)
            DispatchQueue.main.async {
                self.isSettingUpWeb = false
                switch result {
                case .success(let status):
                    self.webAddress = status.baseURL
                    self.web?.setAllowedHost(status.dnsName)
                    UserDefaults.standard.set(true, forKey: Self.webEnabledKey)
                    self.webNote = status.baseURL == nil ? "Tailscale has no name for this Mac yet. Turn on MagicDNS in Tailscale, then try again." : nil
                    self.updateWebPairingURL()
                case .failure(let failure):
                    self.webAddress = nil
                    self.webNote = failure.description
                }
            }
        }
    }

    /// Stops publishing the web app on the tailnet. Paired phones stay paired.
    public func turnOffPhoneWebApp() {
        UserDefaults.standard.set(false, forKey: Self.webEnabledKey)
        webAddress = nil
        webPairingURL = nil
        web?.endSession(reason: "The phone web app was turned off on the Mac")
        DispatchQueue.global(qos: .userInitiated).async { TailscaleServe.disable() }
    }

    /// The command to run by hand if the button can't reach Tailscale.
    public var phoneWebAppCommand: String {
        TailscaleServe.manualCommand(localPort: web?.port ?? WebServer.defaultPort)
    }

    private func updateWebPairingURL() {
        if let base = webAddress, let secret = webSecret {
            webPairingURL = WebPairing.pairingURL(base: base, secret: secret)
        } else {
            webPairingURL = nil
        }
    }

    private func refreshDevices() {
        devices = ((store?.all ?? []) + (webStore?.all ?? [])).sorted { $0.pairedAt < $1.pairedAt }
    }

    // MARK: - Pairing

    /// Opens pairing for both the web app and the iPhone app; each gets its own
    /// one-time secret and QR code, valid for five minutes.
    public func openPairing() {
        pairingExpiresAt = Date().addingTimeInterval(5 * 60)
        web?.openPairing { secret in
            DispatchQueue.main.async {
                self.webSecret = secret
                self.updateWebPairingURL()
            }
        }
        server?.openPairing { link in
            DispatchQueue.main.async {
                self.pairingURL = link?.url()
            }
        }
    }

    public func closePairing() {
        server?.closePairing()
        web?.closePairing()
        pairingURL = nil
        webSecret = nil
        webPairingURL = nil
        pairingExpiresAt = nil
    }

    public func revoke(_ device: PairedDevice) {
        // Fingerprints are SHA-256 values, so a device is only ever in one store.
        server?.revoke(fingerprintHex: device.fingerprintHex)
        web?.revoke(fingerprintHex: device.fingerprintHex)
        devices.removeAll { $0.id == device.id }
    }

    // MARK: - Away mode

    public func setAway(_ on: Bool) {
        away.setOn(on)
        isAway = away.isOn
        server?.setAway(away.isOn)
        web?.setAway(away.isOn)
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

    private func handle(_ event: HostEvent, from transport: Transport) {
        switch event {
        case .listening(let port):
            if transport == .app { self.port = port }
            if connected.isEmpty { statusText = "Ready" }
        case .failed(let message):
            if transport == .web { webNote = message } else { statusText = message }
        case .paired:
            refreshDevices()
        case .pairingClosed:
            if transport == .web {
                webSecret = nil
                webPairingURL = nil
            } else {
                pairingURL = nil
            }
            if pairingURL == nil && webPairingURL == nil { pairingExpiresAt = nil }
        case .sessionStarted(let name):
            // One phone at a time: a new session on one transport ends the other.
            switch transport {
            case .app: web?.endSession(reason: "Another phone connected")
            case .web: server?.endSession(reason: "Another phone connected")
            }
            connected[transport] = name
            connectedDevice = name
            statusText = "Connected"
            refreshDevices()
        case .sessionEnded(_, let reason):
            connected[transport] = nil
            connectedDevice = connected[.web] ?? connected[.app]
            if connectedDevice == nil {
                lastSessionNote = reason
                statusText = "Ready"
            }
        }
    }
}
