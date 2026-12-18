#if os(macOS)
import Foundation
import Security
import XCTest

/// Temporary diagnostics: starts from a key creation that works in CI and adds one
/// step of TLSIdentityStore.create at a time, printing each result. Never fails.
final class KeychainProbeTests: XCTestCase {
    func testPrintKeyCreationVariants() {
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        let password = Array("parachute-local-keychain".utf8)
        let longLabel = "com.replynodes.parachute.tests.\(UUID().uuidString)"

        func attempt(_ name: String, settings: Bool = false, chmod: Bool = false, tag: Bool = false,
                     appSupport: Bool = false, label: String = "diag", access: Bool = true) {
            let dir: String
            if appSupport {
                let base = try! FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
                let url = base.appendingPathComponent("ParachuteDiag", isDirectory: true)
                try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                dir = url.path + "/"
            } else {
                dir = NSTemporaryDirectory()
            }
            let path = dir + "diag-\(UUID().uuidString).keychain"
            var keychain: SecKeychain?
            let created = SecKeychainCreate(path, UInt32(password.count), password, false, nil, &keychain)
            guard created == errSecSuccess, let keychain else { print("DIAG \(name): create keychain \(created)"); return }
            defer { SecKeychainDelete(keychain) }
            if settings {
                var s = SecKeychainSettings(version: 1, lockOnSleep: false, useLockInterval: false, lockInterval: UInt32.max)
                print("DIAG \(name): settings=\(SecKeychainSetSettings(keychain, &s))")
            }
            if chmod {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
            var status: SecKeychainStatus = 0
            _ = SecKeychainGetStatus(keychain, &status)
            var privateAttrs: [String: Any] = [kSecAttrIsPermanent as String: true, kSecAttrLabel as String: label]
            if tag { privateAttrs[kSecAttrApplicationTag as String] = Data(label.utf8) }
            var parameters: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256,
                kSecAttrIsPermanent as String: true,
                kSecUseKeychain as String: keychain,
                kSecPrivateKeyAttrs as String: privateAttrs,
            ]
            if access {
                var secAccess: SecAccess?
                if SecAccessCreate(label as CFString, nil, &secAccess) == errSecSuccess, let secAccess {
                    parameters[kSecAttrAccess as String] = secAccess
                }
            }
            var error: Unmanaged<CFError>?
            let key = SecKeyCreateRandomKey(parameters as CFDictionary, &error)
            print("DIAG \(name): flags=\(status) key \(key == nil ? "FAILED \(String(describing: error?.takeRetainedValue()))" : "OK")")
        }

        do {
            let path = NSTemporaryDirectory() + "diag-defaults-\(UUID().uuidString).keychain"
            var keychain: SecKeychain?
            if SecKeychainCreate(path, UInt32(password.count), password, false, nil, &keychain) == errSecSuccess, let keychain {
                var current = SecKeychainSettings(version: 1, lockOnSleep: false, useLockInterval: false, lockInterval: 0)
                let read = SecKeychainCopySettings(keychain, &current)
                print("DIAG defaults: read=\(read) lockOnSleep=\(current.lockOnSleep) useLockInterval=\(current.useLockInterval) lockInterval=\(current.lockInterval)")
                SecKeychainDelete(keychain)
            }
        }
        attempt("base")
        attempt("settings", settings: true)
        attempt("chmod", chmod: true)
        attempt("tag", tag: true)
        attempt("appSupport", appSupport: true)
        attempt("longLabel", label: longLabel)
        attempt("longLabel+tag", tag: true, label: longLabel)
        attempt("all", settings: true, chmod: true, tag: true, appSupport: true, label: longLabel)
    }
}
#endif
