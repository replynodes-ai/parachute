import Foundation
import XCTest
@testable import ParachuteProtocol

final class FramingTests: XCTestCase {
    func testRoundTrip() throws {
        let payload = Data("hello".utf8)
        let frame = try Framing.encode(kind: .control, payload: payload)
        XCTAssertEqual(frame.count, Framing.headerSize + payload.count)
        let header = try Framing.parseHeader(frame.prefix(Framing.headerSize))
        XCTAssertEqual(header.kind, .control)
        XCTAssertEqual(header.length, payload.count)
        XCTAssertEqual(frame.suffix(payload.count), payload)
    }

    func testRejectsOversizedControlPayload() {
        let big = Data(count: Framing.maxControlPayload + 1)
        XCTAssertThrowsError(try Framing.encode(kind: .control, payload: big))
        // A header claiming a huge control payload is rejected before reading the body.
        var header = Data([0x00, 0x10, 0x00, 0x00])
        header.append(FrameKind.control.rawValue)
        XCTAssertThrowsError(try Framing.parseHeader(header))
    }

    func testRejectsUnknownKind() {
        XCTAssertThrowsError(try Framing.parseHeader(Data([0, 0, 0, 1, 99]))) { error in
            XCTAssertEqual(error as? FramingError, .unknownKind(99))
        }
    }
}

final class VideoFrameTests: XCTestCase {
    func testRoundTripAndAnnexB() throws {
        let sps = Data([0x67, 0x42, 0x00, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let nal = Data([0x65, 0x88, 0x84])
        var avcc = Data([0, 0, 0, UInt8(nal.count)])
        avcc.append(nal)
        let frame = VideoFrame(isKeyframe: true, ptsMicros: 123_456_789, width: 1920, height: 1200, parameterSets: [sps, pps], avcc: avcc)

        let decoded = try VideoFrame.decode(try frame.encoded())
        XCTAssertEqual(decoded, frame)

        let annexB = try frame.annexB()
        var expected = Data([0, 0, 0, 1]) + sps
        expected += Data([0, 0, 0, 1]) + pps
        expected += Data([0, 0, 0, 1]) + nal
        XCTAssertEqual(annexB, expected)
    }

    func testTruncatedFrameThrows() throws {
        let frame = VideoFrame(isKeyframe: false, ptsMicros: 1, width: 2, height: 2, parameterSets: [], avcc: Data([0, 0, 0, 1, 0x41]))
        let bytes = try frame.encoded()
        XCTAssertThrowsError(try VideoFrame.decode(bytes.dropLast()))
    }

    func testAnnexBRejectsBadLength() {
        let frame = VideoFrame(isKeyframe: false, ptsMicros: 1, width: 2, height: 2, parameterSets: [], avcc: Data([0, 0, 0, 9, 0x41]))
        XCTAssertThrowsError(try frame.annexB())
    }
}

final class ControlMessageTests: XCTestCase {
    func testRoundTripAllShapes() throws {
        let messages: [ControlMessage] = [
            .pairRequest(.init(deviceName: "Jack's iPhone", proof: Data(count: 32))),
            .pairResult(.init(ok: true)),
            .hello(.init(sessionId: "0123456789abcdef", deviceName: "iPhone")),
            .welcome(.init(hostName: "Mac", displayWidth: 3024, displayHeight: 1964, streamWidth: 1920, streamHeight: 1246, state: .init(away: true))),
            .attachVideo(.init(sessionId: "0123456789abcdef")),
            .pointer(.init(x: 0.5, y: 0.25, phase: .down, button: .right)),
            .scroll(.init(dx: 0, dy: -120)),
            .key(.init(code: 0x00, modifiers: [.command, .shift], down: true)),
            .text(.init(string: "Xin chào 👋")),
            .requestKeyframe,
            .streamConfig(.init(maxWidth: 1920, fps: 60, bitrateKbps: 8000)),
            .state(.init(locked: true)),
            .ping(.init(t: 42)),
            .pong(.init(t: 42)),
            .bye(.init(reason: "done")),
        ]
        for message in messages {
            let data = try ControlCodec.encode(message)
            XCTAssertEqual(try ControlCodec.decode(data), message)
        }
    }

    func testValidationRejectsBadInput() {
        let bad: [ControlMessage] = [
            .pointer(.init(x: .nan, y: 0, phase: .move)),
            .pointer(.init(x: 3, y: 0, phase: .move)),
            .scroll(.init(dx: 0, dy: 1e9)),
            .text(.init(string: String(repeating: "a", count: 1_001))),
            .text(.init(string: "")),
            .key(.init(code: 0x200, down: true)),
            .hello(.init(sessionId: "short", deviceName: "x")),
            .pairRequest(.init(deviceName: "x", proof: Data(count: 5))),
            .streamConfig(.init(maxWidth: 10_000, fps: 60, bitrateKbps: 8000)),
        ]
        for message in bad {
            XCTAssertThrowsError(try message.validate(), "\(message)")
        }
    }

    func testUnknownTypeFailsToDecode() {
        let json = Data(#"{"type":"format_disk","body":{}}"#.utf8)
        XCTAssertThrowsError(try ControlCodec.decode(json))
    }
}

final class PairingTests: XCTestCase {
    let hostFP = Data((0..<32).map { UInt8($0) })
    let clientFP = Data((0..<32).map { UInt8(255 - $0) })
    let secret = Data((0..<16).map { UInt8($0 * 3) })

    func testProofVerifies() {
        let proof = PairingProof.make(secret: secret, clientFingerprint: clientFP, hostFingerprint: hostFP)
        XCTAssertTrue(PairingProof.verify(proof: proof, secret: secret, clientFingerprint: clientFP, hostFingerprint: hostFP))
    }

    func testProofIsBoundToIdentitiesAndSecret() {
        let proof = PairingProof.make(secret: secret, clientFingerprint: clientFP, hostFingerprint: hostFP)
        XCTAssertFalse(PairingProof.verify(proof: proof, secret: secret, clientFingerprint: hostFP, hostFingerprint: hostFP))
        XCTAssertFalse(PairingProof.verify(proof: proof, secret: Data(count: 16), clientFingerprint: clientFP, hostFingerprint: hostFP))
        XCTAssertFalse(PairingProof.verify(proof: proof.dropLast(), secret: secret, clientFingerprint: clientFP, hostFingerprint: hostFP))
    }

    func testLinkRoundTrip() throws {
        let link = PairingLink(hostFingerprint: hostFP, secret: secret, hostName: "Jack's MacBook & Co", port: 52525,
                               addresses: ["192.168.1.20", "100.101.102.103"], tailscaleName: "jacks-mac.tail1234.ts.net")
        let url = try XCTUnwrap(link.url())
        XCTAssertEqual(url.host, PairingLink.defaultLinkHost)
        XCTAssertNil(url.query, "secret must stay in the fragment")
        XCTAssertEqual(PairingLink(url: url), link)
    }

    func testLinkRejectsTampering() throws {
        let link = PairingLink(hostFingerprint: hostFP, secret: secret, hostName: "Mac", port: 52525, addresses: [])
        let good = try XCTUnwrap(link.url()).absoluteString
        XCTAssertNil(PairingLink(url: URL(string: good.replacingOccurrences(of: "v=1", with: "v=2"))!))
        XCTAssertNil(PairingLink(url: URL(string: good.replacingOccurrences(of: "p=52525", with: "p=0"))!))
        XCTAssertNil(PairingLink(url: URL(string: "https://parachute.invalid/pair")!))
    }

    func testFingerprintHex() {
        XCTAssertEqual(Fingerprint.fromHex(Fingerprint.hex(hostFP)), hostFP)
        XCTAssertNil(Fingerprint.fromHex("abc"))
        XCTAssertNil(Fingerprint.fromHex("zz"))
    }

    func testRateLimiter() {
        var limiter = RateLimiter(capacity: 2, refillPerSecond: 1)
        XCTAssertTrue(limiter.allow(now: 0))
        XCTAssertTrue(limiter.allow(now: 0))
        XCTAssertFalse(limiter.allow(now: 0.1))
        XCTAssertTrue(limiter.allow(now: 1.2))
    }
}
