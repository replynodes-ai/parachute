import Foundation
import Network
import ParachuteProtocol

/// One TCP connection to the local web server: serves the phone page's static files,
/// or upgrades to a WebSocket at `/ws`. Everything runs on the server queue.
///
/// The server only listens on 127.0.0.1. Phones reach it through `tailscale serve`,
/// which terminates HTTPS with a real certificate for the Mac's tailnet name and
/// forwards plain HTTP here.
final class WebConnection {
    /// Largest message the page may send (JSON input messages are tiny).
    static let maxClientMessage = 64 * 1024
    /// Most sends we let queue up before we stop encoding video for this phone.
    static let maxPendingSends = 6

    let connection: NWConnection
    private let queue: DispatchQueue
    private let assets: WebAssets
    private let isAllowedOrigin: (HTTPRequestHead) -> Bool

    /// Called once after a successful WebSocket upgrade.
    var onUpgrade: ((WebConnection) -> Void)?
    /// A complete text message from the page.
    var onText: ((Data) -> Void)?
    var onClose: (() -> Void)?

    private(set) var isUpgraded = false
    private(set) var isClosed = false
    private(set) var pendingSends = 0
    private var buffer = Data()
    private var fragmentOpcode: WebSocketOpcode?
    private var fragments = Data()

    init(connection: NWConnection, queue: DispatchQueue, assets: WebAssets,
         isAllowedOrigin: @escaping (HTTPRequestHead) -> Bool) {
        self.connection = connection
        self.queue = queue
        self.assets = assets
        self.isAllowedOrigin = isAllowedOrigin
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    // MARK: - Sending

    func sendText(_ data: Data) {
        send(frame: WebSocketFrame(opcode: .text, payload: data))
    }

    func sendBinary(_ data: Data) {
        send(frame: WebSocketFrame(opcode: .binary, payload: data))
    }

    /// Sends a WebSocket close frame, then closes the connection once it is written.
    func close(code: UInt16 = 1000, reason: String = "") {
        guard !isClosed else { return }
        guard isUpgraded else { cancel(); return }
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        payload.append(Data(reason.utf8.prefix(120)))
        let bytes = WebSocketFrame(opcode: .close, payload: payload).encoded()
        isClosed = true
        connection.send(content: bytes, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
            self?.finish()
        })
    }

    func cancel() {
        isClosed = true
        connection.cancel()
        finish()
    }

    private func send(frame: WebSocketFrame) {
        guard isUpgraded, !isClosed else { return }
        pendingSends += 1
        connection.send(content: frame.encoded(), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingSends -= 1
            if error != nil { self.cancel() }
        })
    }

    private func sendRaw(_ data: Data, thenClose: Bool) {
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            if thenClose { self?.cancel() }
        })
    }

    private var finished = false

    private func finish() {
        guard !finished else { return }
        finished = true
        isClosed = true
        let callback = onClose
        onClose = nil
        onText = nil
        onUpgrade = nil
        callback?()
    }

    // MARK: - Receiving

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                if self.isUpgraded { self.processFrames() } else { self.processHTTP() }
            }
            if isComplete || error != nil {
                self.cancel()
                return
            }
            if !self.isClosed { self.receive() }
        }
    }

    private func processHTTP() {
        switch HTTPRequestHead.parse(buffer) {
        case .incomplete:
            return
        case .invalid:
            respond(status: 400, reason: "Bad Request")
        case .complete(let head, let consumed):
            buffer.removeFirst(consumed)
            handle(head)
        }
    }

    private func handle(_ head: HTTPRequestHead) {
        if head.path == "/ws" {
            upgrade(head)
            return
        }
        guard head.method == "GET" || head.method == "HEAD" else {
            respond(status: 405, reason: "Method Not Allowed")
            return
        }
        guard let asset = assets.asset(for: head.path) else {
            respond(status: 404, reason: "Not Found")
            return
        }
        var headers = Self.securityHeaders
        headers.append(("Content-Type", asset.contentType))
        headers.append(("Connection", "close"))
        var response = HTTPResponse.make(status: 200, reason: "OK", headers: headers, body: asset.data)
        if head.method == "HEAD", let end = response.range(of: Data("\r\n\r\n".utf8)) {
            // Same headers (Content-Length describes the GET body), no body.
            response = response.subdata(in: response.startIndex..<end.upperBound)
        }
        sendRaw(response, thenClose: true)
    }

    private func upgrade(_ head: HTTPRequestHead) {
        guard head.isWebSocketUpgrade,
              head.header("sec-websocket-version") == "13",
              let key = head.header("sec-websocket-key"), WebSocketHandshake.isValidKey(key)
        else {
            respond(status: 400, reason: "Bad Request")
            return
        }
        guard isAllowedOrigin(head) else {
            respond(status: 403, reason: "Forbidden")
            return
        }
        let response = HTTPResponse.make(status: 101, reason: "Switching Protocols", headers: [
            ("Upgrade", "websocket"),
            ("Connection", "Upgrade"),
            ("Sec-WebSocket-Accept", WebSocketHandshake.acceptKey(for: key)),
        ])
        connection.send(content: response, completion: .contentProcessed { _ in })
        isUpgraded = true
        onUpgrade?(self)
        if !buffer.isEmpty { processFrames() }
    }

    private func respond(status: Int, reason: String) {
        var headers = Self.securityHeaders
        headers.append(("Content-Type", "text/plain; charset=utf-8"))
        headers.append(("Connection", "close"))
        sendRaw(HTTPResponse.make(status: status, reason: reason, headers: headers, body: Data(reason.utf8)), thenClose: true)
    }

    private func processFrames() {
        while !isClosed {
            let result: WebSocketFrame.DecodeResult
            do {
                result = try WebSocketFrame.decode(buffer, requireMask: true, maxPayload: Self.maxClientMessage)
            } catch WebSocketError.tooLarge {
                close(code: 1009, reason: "Message too large")
                return
            } catch {
                close(code: 1002, reason: "Protocol error")
                return
            }
            guard case .frame(let frame, let consumed) = result else { return }
            buffer.removeFirst(consumed)
            handle(frame)
        }
    }

    private func handle(_ frame: WebSocketFrame) {
        switch frame.opcode {
        case .ping:
            send(frame: WebSocketFrame(opcode: .pong, payload: frame.payload))
        case .pong:
            break
        case .close:
            close(code: 1000)
        case .text, .binary:
            guard fragmentOpcode == nil else { close(code: 1002, reason: "Protocol error"); return }
            if frame.fin {
                deliver(opcode: frame.opcode, payload: frame.payload)
            } else {
                fragmentOpcode = frame.opcode
                fragments = frame.payload
            }
        case .continuation:
            guard let opcode = fragmentOpcode else { close(code: 1002, reason: "Protocol error"); return }
            fragments.append(frame.payload)
            guard fragments.count <= Self.maxClientMessage else { close(code: 1009, reason: "Message too large"); return }
            if frame.fin {
                fragmentOpcode = nil
                let payload = fragments
                fragments = Data()
                deliver(opcode: opcode, payload: payload)
            }
        }
    }

    private func deliver(opcode: WebSocketOpcode, payload: Data) {
        guard opcode == .text else {
            close(code: 1003, reason: "Text only")
            return
        }
        onText?(payload)
    }

    static let securityHeaders: [(String, String)] = [
        ("Cache-Control", "no-store"),
        ("X-Content-Type-Options", "nosniff"),
        ("Referrer-Policy", "no-referrer"),
        ("X-Frame-Options", "DENY"),
        ("Content-Security-Policy",
         "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"),
    ]
}

/// The phone page's files, bundled with ParachuteHost and read once.
struct WebAssets {
    struct Asset {
        let data: Data
        let contentType: String
    }

    private static let types = [
        "html": "text/html; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "svg": "image/svg+xml",
        "webmanifest": "application/manifest+json",
    ]

    private var files: [String: Asset] = [:]

    /// Loads every file in the bundled `Web` folder. Only these exact paths are ever
    /// served, so nothing outside the folder can be reached.
    static func load() -> WebAssets {
        var assets = WebAssets()
        guard let folder = Bundle.module.url(forResource: "Web", withExtension: nil),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return assets }
        for name in names {
            let ext = (name as NSString).pathExtension.lowercased()
            guard let type = types[ext],
                  let data = try? Data(contentsOf: folder.appendingPathComponent(name))
            else { continue }
            assets.files["/" + name] = Asset(data: data, contentType: type)
        }
        if let index = assets.files["/index.html"] {
            assets.files["/"] = index
        }
        return assets
    }

    func asset(for path: String) -> Asset? {
        files[path]
    }
}
