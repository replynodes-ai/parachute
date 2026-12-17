import Crypto
import Foundation

public enum Fingerprint {
    /// SHA-256 of a DER-encoded certificate. This is what both sides pin.
    public static func sha256(_ der: Data) -> Data {
        Data(SHA256.hash(data: der))
    }

    public static func hex(_ fingerprint: Data) -> String {
        fingerprint.map { String(format: "%02x", $0) }.joined()
    }

    public static func fromHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}

/// Proof that the phone saw the QR code: HMAC-SHA256 keyed with the one-time secret
/// over a fixed context plus both certificate fingerprints. Binding both fingerprints
/// means a proof captured on one connection can't be replayed for another identity.
public enum PairingProof {
    static let context = Data("parachute-pair-v1".utf8)

    static func message(clientFingerprint: Data, hostFingerprint: Data) -> Data {
        var message = context
        message.append(clientFingerprint)
        message.append(hostFingerprint)
        return message
    }

    public static func make(secret: Data, clientFingerprint: Data, hostFingerprint: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(
            for: message(clientFingerprint: clientFingerprint, hostFingerprint: hostFingerprint),
            using: SymmetricKey(data: secret)
        )
        return Data(mac)
    }

    /// Constant-time comparison via CryptoKit.
    public static func verify(proof: Data, secret: Data, clientFingerprint: Data, hostFingerprint: Data) -> Bool {
        guard proof.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof,
            authenticating: message(clientFingerprint: clientFingerprint, hostFingerprint: hostFingerprint),
            using: SymmetricKey(data: secret)
        )
    }
}

/// Everything the phone needs to pair, carried in the QR code as a universal link.
/// The data sits in the URL fragment (after `#`), which browsers never send to the
/// server, so the secret can't end up in our web server's logs.
///
/// `https://<linkHost>/pair#v=1&h=<host fp>&s=<secret>&n=<name>&p=<port>&a=<addr,addr>&t=<tailscale name>`
public struct PairingLink: Equatable, Sendable {
    /// Placeholder until the product domain exists. Universal links also need an
    /// apple-app-site-association file on that domain.
    public static let defaultLinkHost = "parachute.invalid"
    public static let secretLength = 16
    public static let maxAddresses = 8

    public var hostFingerprint: Data
    public var secret: Data
    public var hostName: String
    public var port: UInt16
    public var addresses: [String]
    public var tailscaleName: String?

    public init(hostFingerprint: Data, secret: Data, hostName: String, port: UInt16, addresses: [String], tailscaleName: String? = nil) {
        self.hostFingerprint = hostFingerprint
        self.secret = secret
        self.hostName = hostName
        self.port = port
        self.addresses = addresses
        self.tailscaleName = tailscaleName
    }

    public func url(linkHost: String = PairingLink.defaultLinkHost) -> URL? {
        var components = URLComponents()
        var items = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "h", value: Base64URL.encode(hostFingerprint)),
            URLQueryItem(name: "s", value: Base64URL.encode(secret)),
            URLQueryItem(name: "n", value: hostName),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "a", value: addresses.prefix(Self.maxAddresses).joined(separator: ",")),
        ]
        if let tailscaleName { items.append(URLQueryItem(name: "t", value: tailscaleName)) }
        components.queryItems = items
        guard let fragment = components.percentEncodedQuery else { return nil }
        return URL(string: "https://\(linkHost)/pair#\(fragment)")
    }

    public init?(url: URL) {
        guard let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment else { return nil }
        var components = URLComponents()
        components.percentEncodedQuery = fragment
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { values[item.name] = value }
        }
        guard values["v"] == "1",
              let h = values["h"].flatMap(Base64URL.decode), h.count == 32,
              let s = values["s"].flatMap(Base64URL.decode), s.count == Self.secretLength,
              let name = values["n"], !name.isEmpty, name.count <= ControlMessage.maxNameLength,
              let portString = values["p"], let port = UInt16(portString), port != 0
        else { return nil }
        let addresses = (values["a"] ?? "")
            .split(separator: ",")
            .map(String.init)
            .filter { !$0.isEmpty && $0.count <= 64 }
        guard addresses.count <= Self.maxAddresses else { return nil }
        let tailscale = values["t"].flatMap { $0.isEmpty || $0.count > 253 ? nil : $0 }
        self.init(hostFingerprint: h, secret: s, hostName: name, port: port, addresses: addresses, tailscaleName: tailscale)
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }
}

/// Token bucket used to cap input events and connection attempts.
public struct RateLimiter: Sendable {
    public let capacity: Double
    public let refillPerSecond: Double
    private var tokens: Double
    private var last: TimeInterval?

    public init(capacity: Double, refillPerSecond: Double) {
        self.capacity = capacity
        self.refillPerSecond = refillPerSecond
        self.tokens = capacity
    }

    public mutating func allow(now: TimeInterval) -> Bool {
        if let last {
            tokens = min(capacity, tokens + max(0, now - last) * refillPerSecond)
        }
        last = now
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}
