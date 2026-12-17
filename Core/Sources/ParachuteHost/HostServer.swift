import Foundation
import Network
import ParachuteKit
import ParachuteProtocol

public enum HostEvent {
    case listening(port: UInt16)
    case failed(String)
    case paired(PairedDevice)
    case pairingClosed
    case sessionStarted(deviceName: String)
    case sessionEnded(deviceName: String, reason: String)
}

/// QUIC server on the Mac. One phone controls the Mac at a time.
///
/// Stream protocol: a phone opens a QUIC connection and its first stream is the
/// control stream (`pairRequest` or `hello`). After `welcome`, it opens a second stream
/// and sends `attachVideo`; the Mac then writes video frames on that stream.
///
/// Everything here runs on `queue`.
public final class HostServer {
    public let identity: TLSIdentity
    public let store: PairingStore
    public let queue = DispatchQueue(label: "com.replynodes.parachute.host")

    /// Delivered on the main thread.
    public var onEvent: ((HostEvent) -> Void)?

    private var listener: NWListener?
    private var pairing: PairingWindow?
    private var session: HostSession?
    private var pendingAuth: [ObjectIdentifier: FramedConnection] = [:]
    private var connectionLimiter = RateLimiter(capacity: 20, refillPerSecond: 1)
    private let input = InputInjector()
    private var hostState = ControlMessage.HostState()
    private let serviceName: String
    private(set) var port: UInt16?

    public init(identity: TLSIdentity, store: PairingStore) {
        self.identity = identity
        self.store = store
        // Random Bonjour name: don't broadcast "Jack's MacBook" on public Wi-Fi.
        serviceName = "parachute-" + String(UUID().uuidString.prefix(8)).lowercased()
    }

    // MARK: - Lifecycle

    public func start(preferredPort: UInt16 = ParachuteQUIC.defaultPort) {
        queue.async { self.startListener(preferredPort: preferredPort) }
    }

    public func stop() {
        queue.async {
            self.session?.end(reason: "Mac app quit")
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func startListener(preferredPort: UInt16) {
        let parameters = ParachuteQUIC.parameters(identity: identity, isServer: true, queue: queue) { [weak self] fingerprint in
            self?.allowHandshake(from: fingerprint) ?? false
        }
        let newListener: NWListener
        do {
            if let port = NWEndpoint.Port(rawValue: preferredPort), let l = try? NWListener(using: parameters, on: port) {
                newListener = l
            } else {
                newListener = try NWListener(using: parameters)
            }
        } catch {
            emit(.failed("Could not start listener: \(error.localizedDescription)"))
            return
        }
        newListener.service = NWListener.Service(name: serviceName, type: ParachuteQUIC.bonjourType)
        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self else { return }
            switch state {
            case .ready:
                let port = newListener?.port?.rawValue ?? 0
                self.port = port
                self.emit(.listening(port: port))
            case .failed(let error):
                self.emit(.failed("Listener failed: \(error.localizedDescription)"))
            default:
                break
            }
        }
        newListener.start(queue: queue)
        listener = newListener
    }

    // MARK: - Pairing

    /// Opens the "Add iPhone" window and returns the link for the QR code.
    public func openPairing(completion: @escaping (PairingLink?) -> Void) {
        queue.async {
            guard let port = self.port else { completion(nil); return }
            let window = PairingWindow()
            self.pairing = window
            let link = PairingLink(
                hostFingerprint: self.identity.fingerprint,
                secret: window.secret,
                hostName: String(NetworkInfo.hostName.prefix(ControlMessage.maxNameLength)),
                port: port,
                addresses: Array(NetworkInfo.ipv4Addresses().prefix(PairingLink.maxAddresses))
            )
            completion(link)
        }
    }

    public func closePairing() {
        queue.async {
            self.pairing = nil
        }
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
                session.end(reason: "This iPhone was removed on the Mac")
            }
        }
    }

    func currentState() -> ControlMessage.HostState {
        var state = hostState
        state.locked = ScreenLock.isLocked
        return state
    }

    // MARK: - Connections

    /// TLS verify callback: paired phones always; unknown phones only while the
    /// pairing window is open (and then they may only send `pairRequest`).
    private func allowHandshake(from fingerprint: Data) -> Bool {
        if store.contains(fingerprint) { return true }
        return pairing?.isOpen ?? false
    }

    private func accept(_ connection: NWConnection) {
        guard connectionLimiter.allow(now: ProcessInfo.processInfo.systemUptime) else {
            connection.cancel()
            return
        }
        let framed = FramedConnection(connection: connection, queue: queue)
        let key = ObjectIdentifier(framed)
        pendingAuth[key] = framed
        framed.onControl = { [weak self, weak framed] message in
            guard let self, let framed else { return }
            self.pendingAuth[key] = nil
            self.handleFirstMessage(message, on: framed)
        }
        framed.onClose = { [weak self] _ in
            self?.pendingAuth[key] = nil
        }
        framed.start()
        // A stream that says nothing within 10 s is dropped.
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak framed] in
            guard let self, let framed, self.pendingAuth[key] != nil else { return }
            self.pendingAuth[key] = nil
            framed.cancel()
        }
    }

    private func handleFirstMessage(_ message: ControlMessage, on framed: FramedConnection) {
        guard let fingerprint = framed.peerFingerprint else {
            framed.close(saying: .bye(.init(reason: "No client certificate")))
            return
        }
        switch message {
        case .pairRequest(let request):
            handlePairing(request, fingerprint: fingerprint, on: framed)

        case .hello(let hello):
            guard store.contains(fingerprint) else {
                framed.close(saying: .bye(.init(reason: "This iPhone is not paired with this Mac")))
                return
            }
            guard hello.protocolVersion == parachuteProtocolVersion else {
                framed.close(saying: .bye(.init(reason: "Please update the app")))
                return
            }
            startSession(hello, fingerprint: fingerprint, on: framed)

        case .attachVideo(let attach):
            guard let session, session.id == attach.sessionId, session.deviceFingerprint == fingerprint else {
                framed.cancel()
                return
            }
            session.attachVideo(framed)

        default:
            framed.cancel()
        }
    }

    private func handlePairing(_ request: ControlMessage.PairRequest, fingerprint: Data, on framed: FramedConnection) {
        guard let window = pairing,
              window.check(proof: request.proof, clientFingerprint: fingerprint, hostFingerprint: identity.fingerprint)
        else {
            framed.close(saying: .pairResult(.init(ok: false, reason: "Pairing code is wrong or expired")))
            if let window = pairing, !window.isOpen {
                pairing = nil
                emit(.pairingClosed)
            }
            return
        }
        pairing = nil
        store.add(fingerprint: fingerprint, name: request.deviceName)
        framed.send(.pairResult(.init(ok: true)))
        if let device = store.device(for: fingerprint) { emit(.paired(device)) }
        emit(.pairingClosed)
        // The phone may continue with `hello` on the same stream.
        framed.onControl = { [weak self, weak framed] message in
            guard let self, let framed else { return }
            framed.onControl = nil
            self.handleFirstMessage(message, on: framed)
        }
    }

    private func startSession(_ hello: ControlMessage.Hello, fingerprint: Data, on framed: FramedConnection) {
        if let existing = session {
            if existing.deviceFingerprint == fingerprint {
                existing.end(reason: "Reconnected")
            } else {
                framed.close(saying: .bye(.init(reason: "Another iPhone is using this Mac")))
                return
            }
        }
        store.markSeen(fingerprint)
        let name = store.device(for: fingerprint)?.name ?? hello.deviceName
        let newSession = HostSession(
            id: hello.sessionId,
            deviceFingerprint: fingerprint,
            deviceName: name,
            control: framed,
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

    private func emit(_ event: HostEvent) {
        DispatchQueue.main.async { self.onEvent?(event) }
    }
}
