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
        #if os(macOS)
        deletePrivateKeychain(label: label)
        #else
        for itemClass in [kSecClassCertificate, kSecClassKey] {
            let query: [String: Any] = [kSecClass as String: itemClass, kSecAttrLabel as String: label]
            SecItemDelete(query as CFDictionary)
        }
        #endif
    }

    static func load(label: String) throws -> TLSIdentity? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        #if os(macOS)
        // The private keychain belongs to this label and holds only this certificate.
        // Don't match on kSecAttrLabel: a file-based keychain can store the
        // certificate's own name as its label instead of the one passed to SecItemAdd.
        guard let keychain = try privateKeychain(label: label, create: false) else { return nil }
        query[kSecMatchSearchList as String] = [keychain]
        #else
        query[kSecAttrLabel as String] = label
        #endif
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item else { throw TLSIdentityError.keychain(status, "find certificate") }
        let certificate = item as! SecCertificate
        guard let identity = try identity(for: certificate, label: label) else { return nil }
        return TLSIdentity(identity: identity, certificateDER: SecCertificateCopyData(certificate) as Data)
    }

    static func create(label: String, commonName: String) throws -> TLSIdentity {
        delete(label: label)

        #if os(macOS)
        // A private file-based keychain: works for unsigned or ad-hoc signed builds,
        // which cannot use the data-protection keychain (error -34018).
        guard let keychain = try privateKeychain(label: label, create: true) else {
            throw TLSIdentityError.keychain(errSecNoSuchKeychain, "open private keychain")
        }
        // The key is generated inside that keychain. Adding a key that was created in
        // memory (SecKeyCreateWithData + SecItemAdd with kSecValueRef) is rejected by
        // file-based keychains with errSecParam (-50).
        let secKey = try createPrivateKey(in: keychain, label: label)
        let signingKey = try Certificate.PrivateKey(secKey)
        #else
        let privateKey = P256.Signing.PrivateKey()
        try storePrivateKey(privateKey, label: label)
        let signingKey = Certificate.PrivateKey(privateKey)
        #endif

        let name = try DistinguishedName {
            CommonName(commonName)
        }
        let now = Date()
        let certificate = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: signingKey.publicKey,
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(20 * 365 * 24 * 3600),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
            },
            issuerPrivateKey: signingKey
        )
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        let der = Data(serializer.serializedBytes)

        guard let secCertificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw TLSIdentityError.keyConversion("certificate DER rejected")
        }
        var addCertificate: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: secCertificate,
            kSecAttrLabel as String: label,
        ]
        #if os(macOS)
        addCertificate[kSecUseKeychain as String] = keychain
        #endif
        let status = SecItemAdd(addCertificate as CFDictionary, nil)
        guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "add certificate") }

        guard let identity = try identity(for: secCertificate, label: label) else {
            throw TLSIdentityError.keychain(errSecItemNotFound, "identity not formed")
        }
        return TLSIdentity(identity: identity, certificateDER: der)
    }

    #if os(macOS)
    /// Generates a P-256 private key directly inside `keychain`, labelled so that it can
    /// be found again and paired with the certificate.
    private static func createPrivateKey(in keychain: SecKeychain, label: String) throws -> SecKey {
        var parameters: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: true,
            kSecUseKeychain as String: keychain,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrLabel as String: label,
                kSecAttrApplicationTag as String: Data(label.utf8),
            ] as [String: Any],
        ]
        var access: SecAccess?
        if SecAccessCreate(label as CFString, nil, &access) == errSecSuccess, let access {
            parameters[kSecAttrAccess as String] = access
        }
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(parameters as CFDictionary, &error) else {
            let cfError = error?.takeRetainedValue()
            let status = cfError.map { OSStatus(truncatingIfNeeded: CFErrorGetCode($0)) } ?? errSecParam
            throw TLSIdentityError.keychain(status, "create key")
        }
        return key
    }
    #else
    /// Stores an in-memory private key in the data-protection keychain.
    private static func storePrivateKey(_ privateKey: P256.Signing.PrivateKey, label: String) throws {
        let keyAttributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(privateKey.x963Representation as CFData, keyAttributes as CFDictionary, &error) else {
            throw TLSIdentityError.keyConversion(String(describing: error?.takeRetainedValue()))
        }
        let addKey: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: secKey,
            kSecAttrLabel as String: label,
            kSecAttrApplicationTag as String: Data(label.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(addKey as CFDictionary, nil)
        guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "add key") }
    }
    #endif

    /// Pairs a stored certificate with its private key.
    private static func identity(for certificate: SecCertificate, label: String) throws -> SecIdentity? {
        #if os(macOS)
        guard let keychain = try privateKeychain(label: label, create: false) else { return nil }
        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate([keychain] as CFTypeRef, certificate, &identity)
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

    #if os(macOS)
    // MARK: private keychain (macOS)

    private static func keychainPath(label: String) throws -> String {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("Parachute", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let safe = label.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        return dir.appendingPathComponent("\(safe).keychain").path
    }

    // The keychain file lives in a 0700 folder of the user's own account, so the file
    // permissions are the real protection; the password only satisfies the API.
    private static let keychainPassword = Array("parachute-local-keychain".utf8)

    private static func privateKeychain(label: String, create: Bool) throws -> SecKeychain? {
        let path = try keychainPath(label: label)
        var keychain: SecKeychain?
        if FileManager.default.fileExists(atPath: path) {
            var status = SecKeychainOpen(path, &keychain)
            guard status == errSecSuccess, let keychain else { throw TLSIdentityError.keychain(status, "open keychain") }
            status = SecKeychainUnlock(keychain, UInt32(keychainPassword.count), keychainPassword, true)
            guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "unlock keychain") }
            return keychain
        }
        guard create else { return nil }
        var status = SecKeychainCreate(path, UInt32(keychainPassword.count), keychainPassword, false, nil, &keychain)
        guard status == errSecSuccess, let keychain else { throw TLSIdentityError.keychain(status, "create keychain") }
        // No SecKeychainSetSettings here: changing the lock settings asks for the keychain
        // password in a dialog (errSecAuthFailed when no dialog can be shown) and leaves
        // the keychain locked, so creating the key then fails. Unlock explicitly instead.
        status = SecKeychainUnlock(keychain, UInt32(keychainPassword.count), keychainPassword, true)
        guard status == errSecSuccess else { throw TLSIdentityError.keychain(status, "unlock keychain") }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        return keychain
    }

    private static func deletePrivateKeychain(label: String) {
        guard let path = try? keychainPath(label: label) else { return }
        // Opening a path with no file behind it leaves a keychain reference that a later
        // SecKeychainCreate at the same path can reuse in a locked state, so only open
        // a keychain that exists.
        guard FileManager.default.fileExists(atPath: path) else { return }
        var keychain: SecKeychain?
        if SecKeychainOpen(path, &keychain) == errSecSuccess, let keychain {
            SecKeychainDelete(keychain)
        }
        try? FileManager.default.removeItem(atPath: path)
    }
    #endif
}
