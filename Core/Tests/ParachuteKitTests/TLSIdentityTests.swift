#if os(macOS)
import Foundation
@testable import ParachuteKit
import Security
import XCTest

/// Exercises the real private file-based keychain, the same way the Mac app and
/// parachute-probe do. Each test uses its own label, so it gets its own keychain file
/// and never touches the identities of an installed app or probe.
final class TLSIdentityTests: XCTestCase {
    private var label = ""

    override func setUp() {
        super.setUp()
        label = "com.replynodes.parachute.tests.\(UUID().uuidString)"
        // A CI machine has nobody to answer a keychain dialog, so make any call that
        // would show one fail with errSecInteractionNotAllowed instead of hanging.
        SecKeychainSetUserInteractionAllowed(false)
    }

    override func tearDown() {
        TLSIdentityStore.delete(label: label)
        SecKeychainSetUserInteractionAllowed(true)
        super.tearDown()
    }

    func testCreateMakesAUsableIdentity() throws {
        let identity = try TLSIdentityStore.loadOrCreate(label: label, commonName: "Parachute Test")
        XCTAssertFalse(identity.certificateDER.isEmpty)
        XCTAssertEqual(identity.fingerprint.count, 32)
        try assertPrivateKeyMatchesCertificate(identity)
    }

    func testLoadReturnsTheStoredIdentity() throws {
        let created = try TLSIdentityStore.loadOrCreate(label: label, commonName: "Parachute Test")
        let loaded = try XCTUnwrap(try TLSIdentityStore.load(label: label))
        XCTAssertEqual(loaded.fingerprint, created.fingerprint)
        try assertPrivateKeyMatchesCertificate(loaded)

        let again = try TLSIdentityStore.loadOrCreate(label: label, commonName: "Parachute Test")
        XCTAssertEqual(again.fingerprint, created.fingerprint)
    }

    func testDeleteRotatesTheIdentity() throws {
        let first = try TLSIdentityStore.loadOrCreate(label: label, commonName: "Parachute Test")
        TLSIdentityStore.delete(label: label)
        XCTAssertNil(try TLSIdentityStore.load(label: label))

        let second = try TLSIdentityStore.loadOrCreate(label: label, commonName: "Parachute Test")
        XCTAssertNotEqual(second.fingerprint, first.fingerprint)
        try assertPrivateKeyMatchesCertificate(second)
    }

    /// Signs with the identity's private key and verifies with its certificate's public key.
    private func assertPrivateKeyMatchesCertificate(_ identity: TLSIdentity,
                                                    file: StaticString = #filePath, line: UInt = #line) throws {
        var privateKey: SecKey?
        XCTAssertEqual(SecIdentityCopyPrivateKey(identity.identity, &privateKey), errSecSuccess, file: file, line: line)
        let key = try XCTUnwrap(privateKey, file: file, line: line)

        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, identity.certificateDER as CFData),
                                        file: file, line: line)
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate), file: file, line: line)

        let message = Data("parachute".utf8) as CFData
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, message, &error) else {
            XCTFail("signing failed: \(String(describing: error?.takeRetainedValue()))", file: file, line: line)
            return
        }
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, message, signature, &error),
                      "signature did not verify: \(String(describing: error?.takeRetainedValue()))",
                      file: file, line: line)
    }
}
#endif
