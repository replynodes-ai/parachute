import Foundation
import Network
import ParachuteProtocol
import Security

/// QUIC + TLS 1.3 setup shared by the Mac host and the phone.
///
/// Both sides present their own self-signed certificate. Trust is decided only by the
/// `allowPeer` callback, which receives the SHA-256 fingerprint of the peer's
/// certificate. No system trust store or certificate authority is consulted.
public enum ParachuteQUIC {
    public static let alpn = "parachute/1"
    public static let defaultPort: UInt16 = 52525
    public static let bonjourType = "_parachute._udp"

    public static func parameters(
        identity: TLSIdentity,
        isServer: Bool,
        queue: DispatchQueue,
        allowPeer: @escaping (Data) -> Bool
    ) -> NWParameters {
        let quic = NWProtocolQUIC.Options(alpn: [alpn])
        quic.idleTimeout = 30_000 // milliseconds
        let security = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        if let localIdentity = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(security, localIdentity)
        }
        if isServer {
            // Ask the phone for its certificate; the verify block rejects it if absent.
            sec_protocol_options_set_peer_authentication_required(security, true)
        }
        sec_protocol_options_set_verify_block(security, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first
            else {
                complete(false)
                return
            }
            let fingerprint = Fingerprint.sha256(SecCertificateCopyData(leaf) as Data)
            complete(allowPeer(fingerprint))
        }, queue)

        let parameters = NWParameters(quic: quic)
        parameters.includePeerToPeer = false
        return parameters
    }

    /// Fingerprint of the certificate the peer presented on an established stream.
    public static func peerFingerprint(of connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata else {
            return nil
        }
        var leaf: Data?
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
            guard leaf == nil else { return }
            let secCertificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
            leaf = SecCertificateCopyData(secCertificate) as Data
        }
        return leaf.map(Fingerprint.sha256)
    }
}
