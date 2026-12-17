import Crypto
import Foundation
import ParachuteProtocol
import Security
import SwiftASN1
import X509

/// A self-signed certificate plus its private key, kept in the Keychain. Each Mac
/// and each phone has one. Peers pin each other's certificate fingerprint at pairing;
/// no certificate authority is involved.
public struct TLSIdentity {
    public let identity: SecIdentity
    public let certificateDER: Data

    public var fingerprint: Data { Fingerprint.sha256(certificateDER) }
}

public enum TLSIdentityError: Error {
    case keychain(OSStatus, String)
    case keyConversion(String)
}

public enum TLSIdentityStore {
    /// Returns the identity stored under `label`, creating it on first use.
    public static func loadOrCreate(label: String, commonName: String) throws -> TLSIdentity {
        if let existing = try load(label: label) {
            return existing
        }
        return try create(label: label, commonName: commonName)
    }

    /// Deletes the identity (used by "Reset pairing" to rotate the Mac's certificate).
    public static func delete(label: String) {
        for itemClass in [kSecClassCertificate, kSecClassKey] {
            let query: [String: Any] = [kSecClass as String: itemClass, kSecAttrLabel as String: label]
            SecItemDelete(query as CFDictionary)
        }
    }

    static func load(label: String) throws -> TLSIdentity? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item else { throw TLSIdentityError.keychain(status, "find certificate") }
        let certificate = item as! SecCertificate
        guard let identity = try identity(for: certificate) else { return nil }
        return TLSIdentity(identity: identity, certificateDER: SecCertificateCopyData(certificate) as Data)
    }

    static func create(label: String, commonName: String) throws -> TLSIdentity {
        delete(label: label)

        let privateKey = P256.Signing.PrivateKey()
        let name = try DistinguishedName {
            CommonName(commonName)
        }
        let now = Date()
        let certificate = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: Certificate.PublicKey(privateKey.publicKey),
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(20 * 365 * 24 * 3600),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
            },
            issuerPrivateKey: Certificate.PrivateKey(privateKey)
        )
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        let der = Data(serializer.serializedBytes)

        // Import the private key into the Keychain as a SecKey.
        let keyAttributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(privateKey.x963Representation as CFData, keyAttributes as CFDictionary, &error) else {
            throw TLSIdentityError.keyConversion(String(describing: error?.takeRetainedValue()))
        }
        var addKey: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: secKey,
            kSecAttrLabel as String: label,
            kSecAttrApplicationTag as String: Data(label.utf8),
        ]
        #if os(iOS)
        addKey[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        var status = SecItemAdd(addKey as CFDictionary, nil)
        guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "add key") }

        guard let secCertificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw TLSIdentityError.keyConversion("certificate DER rejected")
        }
        let addCertificate: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: secCertificate,
            kSecAttrLabel as String: label,
        ]
        status = SecItemAdd(addCertificate as CFDictionary, nil)
        guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "add certificate") }

        guard let identity = try identity(for: secCertificate) else {
            throw TLSIdentityError.keychain(errSecItemNotFound, "identity not formed")
        }
        return TLSIdentity(identity: identity, certificateDER: der)
    }

    /// Pairs a stored certificate with its private key.
    private static func identity(for certificate: SecCertificate) throws -> SecIdentity? {
        #if os(macOS)
        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate(nil, certificate, &identity)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "create identity") }
        return identity
        #else
        let wanted = SecCertificateCopyData(certificate) as Data
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let identities = items as? [SecIdentity] else {
            throw TLSIdentityError.keychain(status, "find identity")
        }
        for candidate in identities {
            var cert: SecCertificate?
            if SecIdentityCopyCertificate(candidate, &cert) == errSecSuccess,
               let cert, SecCertificateCopyData(cert) as Data == wanted {
                return candidate
            }
        }
        return nil
        #endif
    }
}
