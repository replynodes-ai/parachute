import Crypto
import Foundation

/// WebSocket (RFC 6455) pieces used by the Mac's web server: the opening handshake
/// key and the frame format. Pure Swift so it can be unit-tested anywhere.
public enum WebSocketOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA

    public var isControl: Bool { rawValue >= 0x8 }
}

public enum WebSocketError: Error, Equatable {
    case protocolError(String)
    case tooLarge
}

public enum WebSocketHandshake {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// `Sec-WebSocket-Accept` for a client's `Sec-WebSocket-Key`.
    public static func acceptKey(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + guid).utf8))
        return Data(digest).base64EncodedString()
    }

    /// A valid key is 16 random bytes in base64.
    public static func isValidKey(_ key: String) -> Bool {
        Data(base64Encoded: key)?.count == 16
    }
}

public struct WebSocketFrame: Equatable, Sendable {
    public var fin: Bool
    public var opcode: WebSocketOpcode
    public var payload: Data

    public init(fin: Bool = true, opcode: WebSocketOpcode, payload: Data) {
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }

    /// Encodes the frame. Servers send unmasked frames; pass `mask` only to build
    /// client frames (tests).
    public func encoded(mask: [UInt8]? = nil) -> Data {
        var out = Data()
        out.append((fin ? 0x80 : 0) | opcode.rawValue)
        let maskBit: UInt8 = mask == nil ? 0 : 0x80
        let length = payload.count
        if length < 126 {
            out.append(maskBit | UInt8(length))
        } else if length <= Int(UInt16.max) {
            out.append(maskBit | 126)
            out.append(UInt8(length >> 8))
            out.append(UInt8(length & 0xFF))
        } else {
            out.append(maskBit | 127)
            let value = UInt64(length)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((value >> UInt64(shift)) & 0xFF))
            }
        }
        if let mask {
            precondition(mask.count == 4, "mask must be 4 bytes")
            out.append(contentsOf: mask)
            var masked = [UInt8](payload)
            for i in masked.indices { masked[i] ^= mask[i % 4] }
            out.append(contentsOf: masked)
        } else {
            out.append(payload)
        }
        return out
    }

    public enum DecodeResult: Equatable, Sendable {
        case incomplete
        case frame(WebSocketFrame, consumed: Int)
    }

    /// Decodes one frame from the start of `data`.
    /// - Parameters:
    ///   - requireMask: true on a server, where every client frame must be masked.
    ///   - maxPayload: larger frames throw `tooLarge` before their body is read.
    public static func decode(_ data: Data, requireMask: Bool, maxPayload: Int) throws -> DecodeResult {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return .incomplete }
        let b0 = bytes[0]
        let b1 = bytes[1]
        guard b0 & 0x70 == 0 else { throw WebSocketError.protocolError("reserved bits set") }
        guard let opcode = WebSocketOpcode(rawValue: b0 & 0x0F) else {
            throw WebSocketError.protocolError("unknown opcode")
        }
        let fin = b0 & 0x80 != 0
        let masked = b1 & 0x80 != 0
        if requireMask && !masked { throw WebSocketError.protocolError("client frame not masked") }

        var offset = 2
        var length = UInt64(b1 & 0x7F)
        if length == 126 {
            guard bytes.count >= offset + 2 else { return .incomplete }
            length = UInt64(bytes[offset]) << 8 | UInt64(bytes[offset + 1])
            offset += 2
        } else if length == 127 {
            guard bytes.count >= offset + 8 else { return .incomplete }
            length = 0
            for i in 0..<8 { length = length << 8 | UInt64(bytes[offset + i]) }
            guard length >> 63 == 0 else { throw WebSocketError.protocolError("length too large") }
            offset += 8
        }
        if opcode.isControl {
            guard fin else { throw WebSocketError.protocolError("fragmented control frame") }
            guard length <= 125 else { throw WebSocketError.protocolError("control frame too long") }
        }
        guard length <= UInt64(maxPayload) else { throw WebSocketError.tooLarge }

        var mask: [UInt8] = []
        if masked {
            guard bytes.count >= offset + 4 else { return .incomplete }
            mask = Array(bytes[offset..<(offset + 4)])
            offset += 4
        }
        let count = Int(length)
        guard bytes.count >= offset + count else { return .incomplete }
        var payload = Array(bytes[offset..<(offset + count)])
        if masked {
            for i in payload.indices { payload[i] ^= mask[i % 4] }
        }
        return .frame(WebSocketFrame(fin: fin, opcode: opcode, payload: Data(payload)), consumed: offset + count)
    }
}
