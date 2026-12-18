import Foundation
import Network
import ParachuteProtocol
import Security

/// The local web server behind the phone web app. Listens on 127.0.0.1 only;
/// `tailscale serve` publishes it to the user's own tailnet over HTTPS.
///
/// Pairing: the Mac shows a QR code with `https://<mac>.<tailnet>.ts.net:8443/#pair=<secret>`.
/// The page sends the secret (`webPair`) over the WebSocket and gets back a random
/// 256-bit device key, which it keeps in the browser and sends (`webHello`) on every
/// later visit. Only the SHA-256 of each key is stored on the Mac.
///
/// One phone controls the Mac at a time. Everything here runs on `queue`.
public final class WebServer {
    public static let defaultPort: UInt16 = 52526
    /// A connection that hasn't paired or said hello within this time is closed.
    static let authTimeout: TimeInterval = 10

    public let store: PairingStore
    public let port: UInt16
    public let queue = DispatchQueue(label: "com.replynodes.parachute.web")

    /// Delivered on the main thread.
    public var onEvent: ((HostEvent) -> Void)?

    private var listener: NWListener?
    private var assets = WebAssets()
    private var pairing: PairingWindow?
    private var session: WebSession?
    private var connections: [ObjectIdentifier: WebConnection] = [:]
    private var connectionLimiter = RateLimiter(capacity: 30, refillPerSecond: 2)
    private let input = InputInjector()
    private var hostState = ControlMessage.HostState()
    private var allowedHosts: Set<String> = []

    public init(store: PairingStore, port: UInt16 = WebServer.defaultPort) {
        self.store = store
        self.port = port
    }

    // MARK: - Lifecycle

    public func start() {
        queue.async { self.startListener() }
    }

    public func stop() {
        queue.async {
            self.session?.end(reason: "Mac app quit")
            self.listener?.cancel()
            self.listener = nil
        }
    }

    /// The tailnet name the page is served from (e.g. `mac.tail1234.ts.net`).
    /// WebSocket upgrades must come from a page on this host or on the request's own host.
    public func setAllowedHost(_ host: String?) {
        queue.async {
            self.allowedHosts = host.map { [$0.lowercased()] } ?? []
        }
    }

    private func startListener() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            emit(.failed("Could not start the phone web app: \(error.localizedDescription)"))
            return
        }
        assets = WebAssets.load()
        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.emit(.listening(port: self.port))
            case .failed(let error):
                self.emit(.failed("Phone web app stopped: \(error.localizedDescription). Is port \(self.port) in use?"))
            default:
                break
            }
        }
        newListener.start(queue: queue)
        listener = newListener
    }

    // MARK: - Pairing

    /// Opens a pairing window and returns its secret for the QR code.
    public func openPairing(completion: @escaping (Data) -> Void) {
        queue.async {
            let window = PairingWindow()
            self.pairing = window
            completion(window.secret)
        }
    }

    public func closePairing() {
        queue.async { self.pairing = nil }
    }

    // MARK: - Away mode / state

    public func setAway(_ away: Bool) {
        queue.async {
            self.hostState.away = away
            self.hostState.curtain = away
            self.session?.send(.state(self.currentState()))
        }
    }

    public func endSession(reason: String) {
        queue.async { self.session?.end(reason: reason) }
    }

    public func revoke(fingerprintHex: String) {
        queue.async {
            self.store.remove(fingerprintHex: fingerprintHex)
            if let session = self.session, Fingerprint.hex(session.deviceFingerprint) == fingerprintHex {
                session.end(reason: "This phone was removed on the Mac")
            }
        }
    }

    private func currentState() -> ControlMessage.HostState {
        var state = hostState
        state.locked = ScreenLock.isLocked
        return state
    }

    // MARK: - Connections

    private func accept(_ nwConnection: NWConnection) {
        // Only Tailscale's local proxy (or a browser on this Mac) can reach us.
        guard Self.isLoopback(nwConnection.endpoint),
              connectionLimiter.allow(now: ProcessInfo.processInfo.systemUptime)
        else {
            nwConnection.cancel()
            return
        }
        let connection = WebConnection(connection: nwConnection, queue: queue, assets: assets) { [weak self] head in
            self?.isAllowedOrigin(head) ?? false
        }
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.onClose = { [weak self] in self?.connections[key] = nil }
        connection.onUpgrade = { [weak self] connection in self?.awaitAuth(on: connection) }
        connection.start()
        // Page loads finish quickly; anything still unauthenticated after this is dropped.
        queue.asyncAfter(deadline: .now() + Self.authTimeout) { [weak self] in
            guard let self, let pending = self.connections[key] else { return }
            self.connections[key] = nil
            if pending.isUpgraded {
                pending.close(code: 1008, reason: "Too slow")
            } else {
                pending.cancel()
            }
        }
    }

    private func awaitAuth(on connection: WebConnection) {
        connection.onText = { [weak self, weak connection] data in
            guard let self, let connection else { return }
            self.handleAuth(data, on: connection)
        }
    }

    private func handleAuth(_ data: Data, on connection: WebConnection) {
        guard let message = try? WebClientMessage.decode(data) else {
            reject(connection, code: "invalid", reason: "Invalid message")
            return
        }
        switch message {
        case .pair(let secretText, let deviceName):
            pair(secretText: secretText, deviceName: deviceName, on: connection)
        case .hello(let tokenText, let deviceName):
            hello(tokenText: tokenText, deviceName: deviceName, on: connection)
        default:
            reject(connection, code: "unpaired", reason: "Say hello first")
        }
    }

    private func pair(secretText: String, deviceName: String, on connection: WebConnection) {
        guard let window = pairing,
              let secret = Base64URL.decode(secretText),
              window.checkSecret(secret)
        else {
            if let window = pairing, !window.isOpen {
                pairing = nil
                emit(.pairingClosed)
            }
            reject(connection, code: "pairing", reason: "This code is wrong or expired. Make a new one on the Mac.")
            return
        }
        pairing = nil
        var token = [UInt8](repeating: 0, count: WebPairing.tokenLength)
        guard SecRandomCopyBytes(kSecRandomDefault, token.count, &token) == errSecSuccess else {
            reject(connection, code: "internal", reason: "Could not make a device key")
            return
        }
        let fingerprint = Fingerprint.sha256(Data(token))
        store.add(fingerprint: fingerprint, name: deviceName)
        if let data = try? WebServerMessage.paired(token: Base64URL.encode(Data(token))).encoded() {
            connection.sendText(data)
        }
        if let device = store.device(for: fingerprint) { emit(.paired(device)) }
        emit(.pairingClosed)
        // The page continues with webHello on the same socket.
    }

    private func hello(tokenText: String, deviceName: String, on connection: WebConnection) {
        guard let token = Base64URL.decode(tokenText), token.count == WebPairing.tokenLength else {
            reject(connection, code: "unpaired", reason: "This phone is not paired with this Mac")
            return
        }
        let fingerprint = Fingerprint.sha256(token)
        guard store.contains(fingerprint) else {
            reject(connection, code: "unpaired", reason: "This phone is not paired with this Mac")
            return
        }
        if let existing = session {
            if existing.deviceFingerprint == fingerprint {
                existing.end(reason: "Reconnected")
            } else {
                reject(connection, code: "busy", reason: "Another phone is using this Mac")
                return
            }
        }
        connections[ObjectIdentifier(connection)] = nil
        store.markSeen(fingerprint)
        let name = store.device(for: fingerprint)?.name ?? deviceName
        let newSession = WebSession(
            deviceFingerprint: fingerprint,
            deviceName: name,
            connection: connection,
            input: input,
            queue: queue,
            state: { [weak self] in self?.currentState() ?? .init() }
        )
        newSession.onEnd = { [weak self, weak newSession] reason in
            guard let self, let ended = newSession else { return }
            if self.session === ended { self.session = nil }
            self.emit(.sessionEnded(deviceName: name, reason: reason))
        }
        session = newSession
        newSession.begin()
        emit(.sessionStarted(deviceName: name))
    }

    private func reject(_ connection: WebConnection, code: String, reason: String) {
        if let data = try? WebServerMessage.error(code: code, reason: reason).encoded() {
            connection.sendText(data)
        }
        connection.close(code: 1008, reason: code)
    }

    /// The page and the socket must share an origin. Tailscale's proxy forwards the
    /// browser's Host header; the tailnet name is also accepted in case it doesn't.
    private func isAllowedOrigin(_ head: HTTPRequestHead) -> Bool {
        guard let origin = head.header("origin"), let url = URL(string: origin), let originHost = url.host?.lowercased() else {
            return false
        }
        var hosts = allowedHosts
        hosts.insert("localhost")
        hosts.insert("127.0.0.1")
        for header in ["host", "x-forwarded-host"] {
            if let value = head.header(header)?.split(separator: ",").first {
                let host = value.trimmingCharacters(in: .whitespaces).split(separator: ":").first.map(String.init) ?? ""
                if !host.isEmpty { hosts.insert(host.lowercased()) }
            }
        }
        return hosts.contains(originHost)
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }

    private func emit(_ event: HostEvent) {
        DispatchQueue.main.async { self.onEvent?(event) }
    }
}
