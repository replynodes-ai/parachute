import Foundation

public let parachuteProtocolVersion = 1

/// Messages on the control stream, JSON-encoded as `{"type": "...", "body": {...}}`.
public enum ControlMessage: Equatable, Sendable {
    // Pairing (only message an unpaired phone may send).
    case pairRequest(PairRequest)
    case pairResult(PairResult)
    // Session setup.
    case hello(Hello)
    case welcome(Welcome)
    /// First message on the video stream; ties it to a control session.
    case attachVideo(AttachVideo)
    // Input, phone to Mac.
    case pointer(Pointer)
    case scroll(Scroll)
    case key(Key)
    case text(Text)
    // Stream control, phone to Mac.
    case requestKeyframe
    case streamConfig(StreamConfig)
    // Status, Mac to phone.
    case state(HostState)
    // Both directions.
    case ping(Ping)
    case pong(Ping)
    case bye(Bye)

    public struct PairRequest: Codable, Equatable, Sendable {
        public var deviceName: String
        /// HMAC-SHA256 over the pairing context, see `PairingProof`.
        public var proof: Data
        public init(deviceName: String, proof: Data) { self.deviceName = deviceName; self.proof = proof }
    }

    public struct PairResult: Codable, Equatable, Sendable {
        public var ok: Bool
        public var reason: String?
        public init(ok: Bool, reason: String? = nil) { self.ok = ok; self.reason = reason }
    }

    public struct Hello: Codable, Equatable, Sendable {
        public var protocolVersion: Int
        public var sessionId: String
        public var deviceName: String
        public init(protocolVersion: Int = parachuteProtocolVersion, sessionId: String, deviceName: String) {
            self.protocolVersion = protocolVersion; self.sessionId = sessionId; self.deviceName = deviceName
        }
    }

    public struct Welcome: Codable, Equatable, Sendable {
        public var hostName: String
        public var displayWidth: Int
        public var displayHeight: Int
        public var streamWidth: Int
        public var streamHeight: Int
        public var state: HostState
        public init(hostName: String, displayWidth: Int, displayHeight: Int, streamWidth: Int, streamHeight: Int, state: HostState) {
            self.hostName = hostName; self.displayWidth = displayWidth; self.displayHeight = displayHeight
            self.streamWidth = streamWidth; self.streamHeight = streamHeight; self.state = state
        }
    }

    public struct AttachVideo: Codable, Equatable, Sendable {
        public var sessionId: String
        public init(sessionId: String) { self.sessionId = sessionId }
    }

    public struct Pointer: Codable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable { case down, move, up }
        public enum Button: String, Codable, Sendable { case left, right }
        /// Normalized 0...1 across the Mac display, origin top-left.
        public var x: Double
        public var y: Double
        public var phase: Phase
        public var button: Button
        public init(x: Double, y: Double, phase: Phase, button: Button = .left) {
            self.x = x; self.y = y; self.phase = phase; self.button = button
        }
    }

    public struct Scroll: Codable, Equatable, Sendable {
        /// Pixel deltas, positive dy scrolls content down.
        public var dx: Double
        public var dy: Double
        public init(dx: Double, dy: Double) { self.dx = dx; self.dy = dy }
    }

    public struct Modifiers: OptionSet, Codable, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let control = Modifiers(rawValue: 1 << 2)
        public static let shift = Modifiers(rawValue: 1 << 3)
    }

    public struct Key: Codable, Equatable, Sendable {
        /// macOS virtual key code (kVK_*).
        public var code: UInt16
        public var modifiers: Modifiers
        public var down: Bool
        public init(code: UInt16, modifiers: Modifiers = [], down: Bool) {
            self.code = code; self.modifiers = modifiers; self.down = down
        }
    }

    public struct Text: Codable, Equatable, Sendable {
        public var string: String
        public init(string: String) { self.string = string }
    }

    public struct StreamConfig: Codable, Equatable, Sendable {
        public var maxWidth: Int
        public var fps: Int
        public var bitrateKbps: Int
        public init(maxWidth: Int, fps: Int, bitrateKbps: Int) {
            self.maxWidth = maxWidth; self.fps = fps; self.bitrateKbps = bitrateKbps
        }
    }

    public struct HostState: Codable, Equatable, Sendable {
        public var locked: Bool
        public var away: Bool
        public var curtain: Bool
        /// "idle", "acting", "paused" or nil when Skydive is not available.
        public var skydive: String?
        public init(locked: Bool = false, away: Bool = false, curtain: Bool = false, skydive: String? = nil) {
            self.locked = locked; self.away = away; self.curtain = curtain; self.skydive = skydive
        }
    }

    public struct Ping: Codable, Equatable, Sendable {
        public var t: UInt64
        public init(t: UInt64) { self.t = t }
    }

    public struct Bye: Codable, Equatable, Sendable {
        public var reason: String
        public init(reason: String) { self.reason = reason }
    }
}

extension ControlMessage: Codable {
    private enum CodingKeys: String, CodingKey { case type, body }

    private enum Kind: String, Codable {
        case pairRequest, pairResult, hello, welcome, attachVideo
        case pointer, scroll, key, text
        case requestKeyframe, streamConfig, state
        case ping, pong, bye
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .pairRequest: self = .pairRequest(try c.decode(PairRequest.self, forKey: .body))
        case .pairResult: self = .pairResult(try c.decode(PairResult.self, forKey: .body))
        case .hello: self = .hello(try c.decode(Hello.self, forKey: .body))
        case .welcome: self = .welcome(try c.decode(Welcome.self, forKey: .body))
        case .attachVideo: self = .attachVideo(try c.decode(AttachVideo.self, forKey: .body))
        case .pointer: self = .pointer(try c.decode(Pointer.self, forKey: .body))
        case .scroll: self = .scroll(try c.decode(Scroll.self, forKey: .body))
        case .key: self = .key(try c.decode(Key.self, forKey: .body))
        case .text: self = .text(try c.decode(Text.self, forKey: .body))
        case .requestKeyframe: self = .requestKeyframe
        case .streamConfig: self = .streamConfig(try c.decode(StreamConfig.self, forKey: .body))
        case .state: self = .state(try c.decode(HostState.self, forKey: .body))
        case .ping: self = .ping(try c.decode(Ping.self, forKey: .body))
        case .pong: self = .pong(try c.decode(Ping.self, forKey: .body))
        case .bye: self = .bye(try c.decode(Bye.self, forKey: .body))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pairRequest(let b): try c.encode(Kind.pairRequest, forKey: .type); try c.encode(b, forKey: .body)
        case .pairResult(let b): try c.encode(Kind.pairResult, forKey: .type); try c.encode(b, forKey: .body)
        case .hello(let b): try c.encode(Kind.hello, forKey: .type); try c.encode(b, forKey: .body)
        case .welcome(let b): try c.encode(Kind.welcome, forKey: .type); try c.encode(b, forKey: .body)
        case .attachVideo(let b): try c.encode(Kind.attachVideo, forKey: .type); try c.encode(b, forKey: .body)
        case .pointer(let b): try c.encode(Kind.pointer, forKey: .type); try c.encode(b, forKey: .body)
        case .scroll(let b): try c.encode(Kind.scroll, forKey: .type); try c.encode(b, forKey: .body)
        case .key(let b): try c.encode(Kind.key, forKey: .type); try c.encode(b, forKey: .body)
        case .text(let b): try c.encode(Kind.text, forKey: .type); try c.encode(b, forKey: .body)
        case .requestKeyframe: try c.encode(Kind.requestKeyframe, forKey: .type)
        case .streamConfig(let b): try c.encode(Kind.streamConfig, forKey: .type); try c.encode(b, forKey: .body)
        case .state(let b): try c.encode(Kind.state, forKey: .type); try c.encode(b, forKey: .body)
        case .ping(let b): try c.encode(Kind.ping, forKey: .type); try c.encode(b, forKey: .body)
        case .pong(let b): try c.encode(Kind.pong, forKey: .type); try c.encode(b, forKey: .body)
        case .bye(let b): try c.encode(Kind.bye, forKey: .type); try c.encode(b, forKey: .body)
        }
    }
}

public enum ControlCodec {
    public static func encode(_ message: ControlMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(message)
    }

    /// Decodes and validates. Anything malformed or out of range throws, and the
    /// caller should close the connection.
    public static func decode(_ data: Data) throws -> ControlMessage {
        let message = try JSONDecoder().decode(ControlMessage.self, from: data)
        try message.validate()
        return message
    }
}

public enum ValidationError: Error, Equatable {
    case invalid(String)
}

extension ControlMessage {
    public static let maxTextLength = 1_000
    public static let maxNameLength = 64

    public func validate() throws {
        func require(_ condition: Bool, _ what: String) throws {
            if !condition { throw ValidationError.invalid(what) }
        }
        switch self {
        case .pairRequest(let r):
            try require(!r.deviceName.isEmpty && r.deviceName.count <= Self.maxNameLength, "deviceName")
            try require(r.proof.count == 32, "proof")
        case .hello(let h):
            try require(h.protocolVersion >= 1, "protocolVersion")
            try require((8...64).contains(h.sessionId.count), "sessionId")
            try require(!h.deviceName.isEmpty && h.deviceName.count <= Self.maxNameLength, "deviceName")
        case .attachVideo(let a):
            try require((8...64).contains(a.sessionId.count), "sessionId")
        case .pointer(let p):
            try require(p.x.isFinite && p.y.isFinite, "pointer finite")
            try require((-0.05...1.05).contains(p.x) && (-0.05...1.05).contains(p.y), "pointer range")
        case .scroll(let s):
            try require(s.dx.isFinite && s.dy.isFinite, "scroll finite")
            try require(abs(s.dx) <= 5_000 && abs(s.dy) <= 5_000, "scroll range")
        case .key(let k):
            try require(k.code <= 0x7F, "key code")
        case .text(let t):
            try require(!t.string.isEmpty && t.string.count <= Self.maxTextLength, "text length")
        case .streamConfig(let c):
            try require((320...3840).contains(c.maxWidth), "maxWidth")
            try require((1...120).contains(c.fps), "fps")
            try require((250...50_000).contains(c.bitrateKbps), "bitrate")
        case .welcome, .pairResult, .requestKeyframe, .state, .ping, .pong:
            break
        case .bye(let b):
            try require(b.reason.count <= 200, "bye reason")
        }
    }
}
