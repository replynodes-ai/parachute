import Foundation

public enum VideoFrameError: Error, Equatable {
    case truncated
    case unsupportedVersion(UInt8)
    case invalid(String)
}

/// One encoded H.264 frame as sent from the Mac to the phone.
///
/// Binary layout (big-endian):
/// ```
/// u8  version (1)
/// u8  flags (bit 0: keyframe)
/// u64 presentation time in microseconds
/// u16 width, u16 height (pixels of the encoded stream)
/// u8  parameter set count, then per set: u16 length + bytes (SPS, PPS; keyframes only)
/// u32 data length + AVCC data (NAL units with 4-byte big-endian length prefixes)
/// ```
public struct VideoFrame: Equatable, Sendable {
    public static let version: UInt8 = 1
    public static let maxParameterSets = 8

    public var isKeyframe: Bool
    public var ptsMicros: UInt64
    public var width: UInt16
    public var height: UInt16
    public var parameterSets: [Data]
    public var avcc: Data

    public init(isKeyframe: Bool, ptsMicros: UInt64, width: UInt16, height: UInt16, parameterSets: [Data], avcc: Data) {
        self.isKeyframe = isKeyframe
        self.ptsMicros = ptsMicros
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
        self.avcc = avcc
    }

    public func encoded() throws -> Data {
        guard parameterSets.count <= Self.maxParameterSets else { throw VideoFrameError.invalid("too many parameter sets") }
        var out = Data(capacity: 32 + avcc.count + parameterSets.reduce(0) { $0 + $1.count + 2 })
        out.append(Self.version)
        out.append(isKeyframe ? 1 : 0)
        out.appendBigEndian(ptsMicros)
        out.appendBigEndian(width)
        out.appendBigEndian(height)
        out.append(UInt8(parameterSets.count))
        for set in parameterSets {
            guard set.count <= Int(UInt16.max) else { throw VideoFrameError.invalid("parameter set too large") }
            out.appendBigEndian(UInt16(set.count))
            out.append(set)
        }
        out.appendBigEndian(UInt32(avcc.count))
        out.append(avcc)
        return out
    }

    public static func decode(_ data: Data) throws -> VideoFrame {
        var reader = ByteReader(data)
        let version = try reader.u8()
        guard version == Self.version else { throw VideoFrameError.unsupportedVersion(version) }
        let flags = try reader.u8()
        let pts = try reader.u64()
        let width = try reader.u16()
        let height = try reader.u16()
        let setCount = Int(try reader.u8())
        guard setCount <= maxParameterSets else { throw VideoFrameError.invalid("too many parameter sets") }
        var sets: [Data] = []
        for _ in 0..<setCount {
            let length = Int(try reader.u16())
            sets.append(Data(try reader.take(length)))
        }
        let dataLength = Int(try reader.u32())
        let avcc = Data(try reader.take(dataLength))
        guard reader.remaining == 0 else { throw VideoFrameError.invalid("trailing bytes") }
        return VideoFrame(isKeyframe: flags & 1 == 1, ptsMicros: pts, width: width, height: height, parameterSets: sets, avcc: avcc)
    }

    /// Converts the frame to an Annex B byte stream (start codes instead of length
    /// prefixes), with parameter sets first. Used by the probe to write a file that
    /// `ffplay` can open.
    public func annexB() throws -> Data {
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        for set in parameterSets {
            out.append(contentsOf: startCode)
            out.append(set)
        }
        var reader = ByteReader(avcc)
        while reader.remaining > 0 {
            let length = Int(try reader.u32())
            out.append(contentsOf: startCode)
            out.append(contentsOf: try reader.take(length))
        }
        return out
    }
}
