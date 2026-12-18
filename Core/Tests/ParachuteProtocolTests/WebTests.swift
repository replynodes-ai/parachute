import Foundation
import XCTest
@testable import ParachuteProtocol

final class WebSocketTests: XCTestCase {
    func testAcceptKeyMatchesRFC6455Example() {
        XCTAssertEqual(WebSocketHandshake.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        XCTAssertTrue(WebSocketHandshake.isValidKey("dGhlIHNhbXBsZSBub25jZQ=="))
        XCTAssertFalse(WebSocketHandshake.isValidKey("short"))
    }

    func testDecodesMaskedClientFrameFromRFC() throws {
        let bytes = Data([0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58])
        guard case .frame(let frame, let consumed) = try WebSocketFrame.decode(bytes, requireMask: true, maxPayload: 1024) else {
            return XCTFail("expected a frame")
        }
        XCTAssertEqual(consumed, bytes.count)
        XCTAssertEqual(frame.opcode, .text)
        XCTAssertTrue(frame.fin)
        XCTAssertEqual(String(decoding: frame.payload, as: UTF8.self), "Hello")
    }

    func testEncodesUnmaskedServerFrameFromRFC() {
        let frame = WebSocketFrame(opcode: .text, payload: Data("Hello".utf8))
        XCTAssertEqual(frame.encoded(), Data([0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f]))
    }

    func testMaskedRoundTripWith16BitLength() throws {
        let payload = Data((0..<300).map { UInt8($0 & 0xFF) })
        let encoded = WebSocketFrame(opcode: .binary, payload: payload).encoded(mask: [1, 2, 3, 4])
        XCTAssertEqual(encoded[1], 0x80 | 126)
        guard case .frame(let frame, let consumed) = try WebSocketFrame.decode(encoded, requireMask: true, maxPayload: 1024) else {
            return XCTFail("expected a frame")
        }
        XCTAssertEqual(consumed, encoded.count)
        XCTAssertEqual(frame.payload, payload)
    }

    func testServerFrameWith64BitLength() throws {
        let payload = Data(repeating: 7, count: 70_000)
        let encoded = WebSocketFrame(opcode: .binary, payload: payload).encoded()
        XCTAssertEqual(encoded[1], 127)
        guard case .frame(let frame, _) = try WebSocketFrame.decode(encoded, requireMask: false, maxPayload: 100_000) else {
            return XCTFail("expected a frame")
        }
        XCTAssertEqual(frame.payload.count, 70_000)
    }

    func testIncompleteInput() throws {
        let encoded = WebSocketFrame(opcode: .text, payload: Data("Hello".utf8)).encoded(mask: [9, 9, 9, 9])
        for cut in 0..<encoded.count {
            XCTAssertEqual(try WebSocketFrame.decode(encoded.prefix(cut), requireMask: true, maxPayload: 1024), .incomplete)
        }
    }

    func testRejectsBadFrames() {
        let unmasked = WebSocketFrame(opcode: .text, payload: Data("x".utf8)).encoded()
        XCTAssertThrowsError(try WebSocketFrame.decode(unmasked, requireMask: true, maxPayload: 1024))

        let big = WebSocketFrame(opcode: .binary, payload: Data(count: 2_000)).encoded(mask: [1, 1, 1, 1])
        XCTAssertThrowsError(try WebSocketFrame.decode(big, requireMask: true, maxPayload: 1024)) { error in
            XCTAssertEqual(error as? WebSocketError, .tooLarge)
        }

        let fragmentedPing = WebSocketFrame(fin: false, opcode: .ping, payload: Data()).encoded(mask: [1, 1, 1, 1])
        XCTAssertThrowsError(try WebSocketFrame.decode(fragmentedPing, requireMask: true, maxPayload: 1024))

        XCTAssertThrowsError(try WebSocketFrame.decode(Data([0xC1, 0x80, 0, 0, 0, 0]), requireMask: true, maxPayload: 1024))
        XCTAssertThrowsError(try WebSocketFrame.decode(Data([0x83, 0x80, 0, 0, 0, 0]), requireMask: true, maxPayload: 1024))
    }
}

final class HTTPRequestHeadTests: XCTestCase {
    func testParsesUpgradeRequest() {
        let text = "GET /ws?x=1 HTTP/1.1\r\nHost: mac.example.ts.net\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\nextra"
        guard case .complete(let head, let consumed) = HTTPRequestHead.parse(Data(text.utf8)) else {
            return XCTFail("expected a head")
        }
        XCTAssertEqual(consumed, text.utf8.count - "extra".utf8.count)
        XCTAssertEqual(head.method, "GET")
        XCTAssertEqual(head.path, "/ws")
        XCTAssertEqual(head.query, "x=1")
        XCTAssertEqual(head.header("HOST"), "mac.example.ts.net")
        XCTAssertTrue(head.isWebSocketUpgrade)
    }

    func testIncompleteAndInvalid() {
        XCTAssertEqual(HTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nHost: a\r\n".utf8)), .incomplete)
        XCTAssertEqual(HTTPRequestHead.parse(Data("GET / HTTP/2\r\n\r\n".utf8)), .invalid)
        XCTAssertEqual(HTTPRequestHead.parse(Data("get / HTTP/1.1\r\n\r\n".utf8)), .invalid)
        XCTAssertEqual(HTTPRequestHead.parse(Data("GET nope HTTP/1.1\r\n\r\n".utf8)), .invalid)
        XCTAssertEqual(HTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nBad header\r\n\r\n".utf8)), .invalid)
        XCTAssertEqual(HTTPRequestHead.parse(Data(repeating: 65, count: HTTPRequestHead.maxSize + 1)), .invalid)
    }

    func testPlainGetIsNotUpgrade() {
        guard case .complete(let head, _) = HTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nHost: a\r\n\r\n".utf8)) else {
            return XCTFail("expected a head")
        }
        XCTAssertFalse(head.isWebSocketUpgrade)
    }
}

final class WebMessageTests: XCTestCase {
    func testDecodesWebMessages() throws {
        XCTAssertEqual(try WebClientMessage.decode(Data(#"{"type":"webPair","body":{"secret":"abc","deviceName":"iPhone"}}"#.utf8)),
                       .pair(secret: "abc", deviceName: "iPhone"))
        XCTAssertEqual(try WebClientMessage.decode(Data(#"{"type":"webHello","body":{"token":"t0k","deviceName":"iPhone"}}"#.utf8)),
                       .hello(token: "t0k", deviceName: "iPhone"))
        XCTAssertEqual(try WebClientMessage.decode(Data(#"{"type":"frameAck","body":{"seq":42}}"#.utf8)), .frameAck(seq: 42))
        XCTAssertEqual(try WebClientMessage.decode(Data(#"{"type":"text","body":{"string":"hi"}}"#.utf8)),
                       .control(.text(.init(string: "hi"))))
    }

    func testRejectsBadWebMessages() {
        XCTAssertThrowsError(try WebClientMessage.decode(Data(#"{"type":"webPair","body":{"secret":"","deviceName":"iPhone"}}"#.utf8)))
        XCTAssertThrowsError(try WebClientMessage.decode(Data(#"{"type":"webHello","body":{"token":"x","deviceName":""}}"#.utf8)))
        XCTAssertThrowsError(try WebClientMessage.decode(Data(#"{"type":"pointer","body":{"x":9,"y":0,"phase":"down","button":"left"}}"#.utf8)))
        XCTAssertThrowsError(try WebClientMessage.decode(Data("not json".utf8)))
    }

    func testEncodesServerMessages() throws {
        XCTAssertEqual(String(decoding: try WebServerMessage.paired(token: "abc").encoded(), as: UTF8.self),
                       #"{"body":{"token":"abc"},"type":"webPaired"}"#)
        XCTAssertEqual(String(decoding: try WebServerMessage.error(code: "busy", reason: "In use").encoded(), as: UTF8.self),
                       #"{"body":{"code":"busy","reason":"In use"},"type":"webError"}"#)
    }

    func testVideoMessageHasSequencePrefix() throws {
        let frame = VideoFrame(isKeyframe: true, ptsMicros: 1, width: 2, height: 2, parameterSets: [Data([1])], avcc: Data([0, 0, 0, 1, 9]))
        let message = try WebVideo.encode(seq: 0x0102_0304, frame: frame)
        XCTAssertEqual(Array(message.prefix(4)), [1, 2, 3, 4])
        XCTAssertEqual(try VideoFrame.decode(message.dropFirst(4)), frame)
    }

    func testConstantTimeEqualAndPairingURL() throws {
        XCTAssertTrue(WebPairing.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 3])))
        XCTAssertFalse(WebPairing.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 4])))
        XCTAssertFalse(WebPairing.constantTimeEqual(Data([1, 2]), Data([1, 2, 3])))
        let url = try XCTUnwrap(WebPairing.pairingURL(base: URL(string: "https://mac.tail1.ts.net:8443")!, secret: Data([0xFB, 0xFF])))
        XCTAssertEqual(url.absoluteString, "https://mac.tail1.ts.net:8443/#pair=-_8")
    }
}

final class HTTPResponseTests: XCTestCase {
    func testResponses() {
        let ok = String(decoding: HTTPResponse.make(status: 200, reason: "OK", headers: [("A", "b")], body: Data("hi".utf8)), as: UTF8.self)
        XCTAssertEqual(ok, "HTTP/1.1 200 OK\r\nA: b\r\nContent-Length: 2\r\n\r\nhi")
        let upgrade = String(decoding: HTTPResponse.make(status: 101, reason: "Switching Protocols"), as: UTF8.self)
        XCTAssertEqual(upgrade, "HTTP/1.1 101 Switching Protocols\r\n\r\n")
    }
}
