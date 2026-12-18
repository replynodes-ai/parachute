import Foundation
import ParachuteProtocol
import Security

public struct PairedDevice: Codable, Identifiable, Equatable, Sendable {
    public var id: String { fingerprintHex }
    public let fingerprintHex: String
    public var name: String
    public let pairedAt: Date
    public var lastSeen: Date?
}

/// Paired phones, stored as JSON in Application Support. Fingerprints are not secret
/// (they identify a certificate, they don't unlock it), so a plain file is fine; it is
/// still written with owner-only permissions. Thread-safe.
public final class PairingStore {
    private let url: URL
    private let lock = NSLock()
    private var devices: [String: PairedDevice] = [:]

    /// - Parameter fileName: phones paired through the app use "devices.json";
    ///   phone browsers paired through the web app use their own file.
    public init(directory: URL, fileName: String = "devices.json") {
        url = directory.appendingPathComponent(fileName)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([PairedDevice].self, from: data) {
            devices = Dictionary(uniqueKeysWithValues: list.map { ($0.fingerprintHex, $0) })
        }
    }

    public var all: [PairedDevice] {
        lock.lock(); defer { lock.unlock() }
        return devices.values.sorted { $0.pairedAt < $1.pairedAt }
    }

    public func contains(_ fingerprint: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return devices[Fingerprint.hex(fingerprint)] != nil
    }

    public func device(for fingerprint: Data) -> PairedDevice? {
        lock.lock(); defer { lock.unlock() }
        return devices[Fingerprint.hex(fingerprint)]
    }

    public func add(fingerprint: Data, name: String) {
        lock.lock()
        let hex = Fingerprint.hex(fingerprint)
        devices[hex] = PairedDevice(fingerprintHex: hex, name: name, pairedAt: Date(), lastSeen: Date())
        let snapshot = Array(devices.values)
        lock.unlock()
        save(snapshot)
    }

    public func markSeen(_ fingerprint: Data) {
        lock.lock()
        let hex = Fingerprint.hex(fingerprint)
        devices[hex]?.lastSeen = Date()
        let snapshot = Array(devices.values)
        lock.unlock()
        save(snapshot)
    }

    public func remove(fingerprintHex: String) {
        lock.lock()
        devices[fingerprintHex] = nil
        let snapshot = Array(devices.values)
        lock.unlock()
        save(snapshot)
    }

    private func save(_ list: [PairedDevice]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// An open "Add iPhone" window: one 128-bit secret, single use, five minutes,
/// at most five wrong proofs. Confined to the server queue.
final class PairingWindow {
    static let lifetime: TimeInterval = 5 * 60
    static let maxFailures = 5

    let secret: Data
    let expiresAt: Date
    private(set) var used = false
    private(set) var failures = 0

    init() {
        var bytes = [UInt8](repeating: 0, count: PairingLink.secretLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        secret = Data(bytes)
        expiresAt = Date().addingTimeInterval(Self.lifetime)
    }

    var isOpen: Bool {
        !used && failures < Self.maxFailures && Date() < expiresAt
    }

    func check(proof: Data, clientFingerprint: Data, hostFingerprint: Data) -> Bool {
        guard isOpen else { return false }
        if PairingProof.verify(proof: proof, secret: secret, clientFingerprint: clientFingerprint, hostFingerprint: hostFingerprint) {
            used = true
            return true
        }
        failures += 1
        return false
    }

    /// Web pairing: the phone page sends the secret itself (from the QR code's URL
    /// fragment), over HTTPS that Tailscale terminates. Same single use, lifetime
    /// and failure limit as the app's proof.
    func checkSecret(_ candidate: Data) -> Bool {
        guard isOpen else { return false }
        if WebPairing.constantTimeEqual(candidate, secret) {
            used = true
            return true
        }
        failures += 1
        return false
    }
}
