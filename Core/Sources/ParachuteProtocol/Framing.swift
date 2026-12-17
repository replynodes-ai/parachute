import Foundation

/// Every message on a Parachute stream is a frame:
/// `[UInt32 big-endian payload length][UInt8 kind][payload]`.
public enum FrameKind: UInt8, Sendable {
    /// JSON-encoded `ControlMessage`.
    case control = 1
    /// Binary-encoded `VideoFrame`.
    case video = 2
}

public enum FramingError: Error, Equatable {
    case tooLarge(Int)
    case unknownKind(UInt8)
    case badHeader
}

public enum Framing {
    public static let headerSize = 5
    public static let maxControlPayload = 64 * 1024
    public static let maxVideoPayload = 8 * 1024 * 1024

    public static func maxPayload(for kind: FrameKind) -> Int {
        switch kind {
        case .control: return maxControlPayload
        case .video: return maxVideoPayload
        }
    }

    public static func encode(kind: FrameKind, payload: Data) throws -> Data {
        guard payload.count <= maxPayload(for: kind) else {
            throw FramingError.tooLarge(payload.count)
        }
        var out = Data(capacity: headerSize + payload.count)
        let length = UInt32(payload.count)
        out.append(UInt8((length >> 24) & 0xFF))
        out.append(UInt8((length >> 16) & 0xFF))
        out.append(UInt8((length >> 8) & 0xFF))
        out.append(UInt8(length & 0xFF))
        out.append(kind.rawValue)
        out.append(payload)
        return out
    }

    /// Parses a 5-byte header. Rejects unknown kinds and oversized payloads before
    /// any payload bytes are read, so a peer cannot make us allocate huge buffers.
    public static func parseHeader(_ header: Data) throws -> (kind: FrameKind, length: Int) {
        let bytes = [UInt8](header)
        guard bytes.count == headerSize else { throw FramingError.badHeader }
        let length = Int(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
        guard let kind = FrameKind(rawValue: bytes[4]) else { throw FramingError.unknownKind(bytes[4]) }
        guard length <= maxPayload(for: kind) else { throw FramingError.tooLarge(length) }
        return (kind, length)
    }
}

/// Reads big-endian integers and byte runs from a buffer, throwing instead of trapping.
struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw VideoFrameError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() throws -> UInt16 {
        let b = try take(2)
        return UInt16(b[0]) << 8 | UInt16(b[1])
    }

    mutating func u32() throws -> UInt32 {
        let b = try take(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    mutating func u64() throws -> UInt64 {
        let hi = UInt64(try u32())
        let lo = UInt64(try u32())
        return hi << 32 | lo
    }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw VideoFrameError.truncated }
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }
}

extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt64) {
        appendBigEndian(UInt32(value >> 32))
        appendBigEndian(UInt32(value & 0xFFFF_FFFF))
    }
}
