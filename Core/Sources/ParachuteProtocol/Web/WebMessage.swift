import Foundation

/// Messages from the phone's web page to the Mac, as JSON text on the WebSocket:
/// `{"type": "...", "body": {...}}`. Besides the web-only messages below, the page
/// sends ordinary `ControlMessage`s (pointer, scroll, key, text, ping...), which are
/// decoded and validated by `ControlCodec`.
public enum WebClientMessage: Equatable, Sendable {
    /// First message after scanning the QR code: the one-time pairing secret.
    case pair(secret: String, deviceName: String)
    /// First message from a paired phone: its device key.
    case hello(token: String, deviceName: String)
    /// The page received video frame `seq`; the Mac uses this for backpressure.
    case frameAck(seq: UInt32)
    case control(ControlMessage)

    public static let maxSecretLength = 128

    private struct Head: Decodable { let type: String }
    private struct Wrapped<Body: Decodable>: Decodable { let body: Body }
    private struct PairBody: Decodable { let secret: String; let deviceName: String }
    private struct HelloBody: Decodable { let token: String; let deviceName: String }
    private struct AckBody: Decodable { let seq: UInt32 }

    public static func decode(_ data: Data) throws -> WebClientMessage {
        let decoder = JSONDecoder()
        let type = try decoder.decode(Head.self, from: data).type
        func checkName(_ name: String) throws {
            guard !name.isEmpty, name.count <= ControlMessage.maxNameLength else {
                throw ValidationError.invalid("deviceName")
            }
        }
        func checkSecret(_ secret: String) throws {
            guard !secret.isEmpty, secret.count <= maxSecretLength else { throw ValidationError.invalid("secret") }
        }
        switch type {
        case "webPair":
            let body = try decoder.decode(Wrapped<PairBody>.self, from: data).body
            try checkName(body.deviceName)
            try checkSecret(body.secret)
            return .pair(secret: body.secret, deviceName: body.deviceName)
        case "webHello":
            let body = try decoder.decode(Wrapped<HelloBody>.self, from: data).body
            try checkName(body.deviceName)
            try checkSecret(body.token)
            return .hello(token: body.token, deviceName: body.deviceName)
        case "frameAck":
            return .frameAck(seq: try decoder.decode(Wrapped<AckBody>.self, from: data).body.seq)
        default:
            return .control(try ControlCodec.decode(data))
        }
    }
}

/// Web-only messages from the Mac to the page. Everything else the Mac sends as text
/// is an ordinary `ControlMessage` (welcome, state, pong, bye); video goes as binary
/// messages, see `WebVideo`.
public enum WebServerMessage: Equatable, Sendable {
    /// Pairing worked; the page keeps `token` and sends it in `webHello` from now on.
    case paired(token: String)
    /// The Mac refused; `code` is machine-readable ("unpaired", "busy", "pairing").
    case error(code: String, reason: String)

    private struct Out<Body: Encodable>: Encodable { let type: String; let body: Body }
    private struct PairedBody: Encodable { let token: String }
    private struct ErrorBody: Encodable { let code: String; let reason: String }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        switch self {
        case .paired(let token):
            return try encoder.encode(Out(type: "webPaired", body: PairedBody(token: token)))
        case .error(let code, let reason):
            return try encoder.encode(Out(type: "webError", body: ErrorBody(code: code, reason: reason)))
        }
    }
}

/// Binary video messages to the page: a big-endian u32 sequence number followed by
/// the `VideoFrame` bytes, unchanged from the QUIC protocol.
public enum WebVideo {
    public static func encode(seq: UInt32, frame: VideoFrame) throws -> Data {
        var out = Data()
        out.appendBigEndian(seq)
        out.append(try frame.encoded())
        return out
    }
}

public enum WebPairing {
    /// Length of the device key the Mac gives a paired phone browser, in bytes.
    public static let tokenLength = 32

    /// Compares two byte strings without stopping at the first difference, so the
    /// time taken doesn't reveal how much of a guessed secret was right.
    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    /// The page URL for the QR code: the secret goes in the fragment, which the
    /// browser never sends to any server (not even Tailscale's proxy).
    public static func pairingURL(base: URL, secret: Data) -> URL? {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = "/"
        components?.query = nil
        components?.fragment = "pair=" + Base64URL.encode(secret)
        return components?.url
    }
}
