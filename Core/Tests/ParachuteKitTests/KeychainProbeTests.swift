#if os(macOS)
import Foundation
import Security
import XCTest

/// Temporary diagnostics: tries the ways of creating a key in a private keychain and
/// prints each result, so CI shows which one macOS accepts. Never fails.
final class KeychainProbeTests: XCTestCase {
    func testPrintKeyCreationVariants() {
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        let password = Array("probe-password".utf8)

        func makeKeychain(_ name: String) -> SecKeychain? {
            let path = NSTemporaryDirectory() + "parachute-probe-\(name)-\(UUID().uuidString).keychain"
            var keychain: SecKeychain?
            let status = SecKeychainCreate(path, UInt32(password.count), password, false, nil, &keychain)
            print("DIAG \(name): SecKeychainCreate=\(status)")
            return keychain
        }

        func attempt(_ name: String, access: Bool, topPermanent: Bool, unlock: Bool) {
            guard let keychain = makeKeychain(name) else { return }
            defer { SecKeychainDelete(keychain) }
            if unlock {
                print("DIAG \(name): unlock=\(SecKeychainUnlock(keychain, UInt32(password.count), password, true))")
            }
            var status: SecKeychainStatus = 0
            print("DIAG \(name): status=\(SecKeychainGetStatus(keychain, &status)) flags=\(status)")
            var parameters: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256,
                kSecUseKeychain as String: keychain,
                kSecPrivateKeyAttrs as String: [
                    kSecAttrIsPermanent as String: true,
                    kSecAttrLabel as String: "diag",
                ] as [String: Any],
            ]
            if topPermanent { parameters[kSecAttrIsPermanent as String] = true }
            if access {
                var secAccess: SecAccess?
                if SecAccessCreate("diag" as CFString, nil, &secAccess) == errSecSuccess, let secAccess {
                    parameters[kSecAttrAccess as String] = secAccess
                }
            }
            var error: Unmanaged<CFError>?
            guard let key = SecKeyCreateRandomKey(parameters as CFDictionary, &error) else {
                print("DIAG \(name): create FAILED \(String(describing: error?.takeRetainedValue()))")
                return
            }
            let message = Data("x".utf8) as CFData
            let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message, &error)
            print("DIAG \(name): create OK, sign \(signature == nil ? "FAILED \(String(describing: error?.takeRetainedValue()))" : "OK")")
        }

        // Same order as TLSIdentityStore.create before this change: open and delete a
        // path that does not exist yet, then create a keychain at that path.
        do {
            let path = NSTemporaryDirectory() + "parachute-probe-reuse-\(UUID().uuidString).keychain"
            var stale: SecKeychain?
            print("DIAG reuse: open-missing=\(SecKeychainOpen(path, &stale))")
            if let stale { print("DIAG reuse: delete-missing=\(SecKeychainDelete(stale))") }
            var keychain: SecKeychain?
            print("DIAG reuse: create=\(SecKeychainCreate(path, UInt32(password.count), password, false, nil, &keychain))")
            if let keychain {
                var status: SecKeychainStatus = 0
                print("DIAG reuse: status=\(SecKeychainGetStatus(keychain, &status)) flags=\(status)")
                let parameters: [String: Any] = [
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeySizeInBits as String: 256,
                    kSecAttrIsPermanent as String: true,
                    kSecUseKeychain as String: keychain,
                ]
                var error: Unmanaged<CFError>?
                let key = SecKeyCreateRandomKey(parameters as CFDictionary, &error)
                print("DIAG reuse: create key \(key == nil ? "FAILED \(String(describing: error?.takeRetainedValue()))" : "OK")")
                SecKeychainDelete(keychain)
            }
        }

        attempt("access+top", access: true, topPermanent: true, unlock: false)
        attempt("access+top+unlock", access: true, topPermanent: true, unlock: true)
        attempt("noaccess+top", access: false, topPermanent: true, unlock: false)
        attempt("noaccess+top+unlock", access: false, topPermanent: true, unlock: true)
        attempt("noaccess+private-only+unlock", access: false, topPermanent: false, unlock: true)
        attempt("access+private-only+unlock", access: true, topPermanent: false, unlock: true)
    }
}
#endif
