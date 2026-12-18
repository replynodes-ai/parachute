import Foundation
import ParachuteProtocol

/// One phone browser controlling the Mac over a WebSocket. Same job as `HostSession`
/// (capture, encode, inject input), with video sent as binary WebSocket messages
/// and flow control by the page's frame acks. Runs on the web server queue.
final class WebSession {
    static let idleTimeout: TimeInterval = 15 * 60
    /// Frames sent but not yet acked by the page before we skip encoding.
    static let maxUnackedFrames: UInt32 = 3

    let deviceFingerprint: Data
    let deviceName: String
    var onEnd: ((String) -> Void)?

    private let connection: WebConnection
    private let input: InputInjector
    private let queue: DispatchQueue
    private let state: () -> ControlMessage.HostState
    private let streamer: ScreenStreamer
    private var limiter = RateLimiter(capacity: 600, refillPerSecond: 300)
    private var lastActivity = ProcessInfo.processInfo.systemUptime
    private var lastSentState: ControlMessage.HostState?
    private var sentSeq: UInt32 = 0
    private var ackedSeq: UInt32 = 0
    private var ended = false
    private var timer: DispatchSourceTimer?

    init(deviceFingerprint: Data, deviceName: String, connection: WebConnection, input: InputInjector,
         queue: DispatchQueue, state: @escaping () -> ControlMessage.HostState) {
        self.deviceFingerprint = deviceFingerprint
        self.deviceName = deviceName
        self.connection = connection
        self.input = input
        self.queue = queue
        self.state = state
        self.streamer = ScreenStreamer(queue: queue)
    }

    /// Phone browsers decode in software or hardware depending on the model; start
    /// lighter than the native app would. The page can ask for more with `streamConfig`.
    static let initialConfig = ScreenStreamer.Config(maxWidth: 1600, fps: 30, bitrateKbps: 5_000)

    func begin() {
        connection.onText = { [weak self] data in self?.receive(data) }
        connection.onClose = { [weak self] in self?.end(reason: "Disconnected") }

        streamer.shouldEncode = { [weak self] in
            guard let self, !self.connection.isClosed else { return false }
            return self.sentSeq &- self.ackedSeq < Self.maxUnackedFrames
                && self.connection.pendingSends < WebConnection.maxPendingSends
        }
        streamer.onFrame = { [weak self] frame in
            guard let self, !self.ended else { return }
            self.sentSeq &+= 1
            guard let message = try? WebVideo.encode(seq: self.sentSeq, frame: frame) else { return }
            self.connection.sendBinary(message)
        }
        streamer.onStopped = { [weak self] error in
            self?.end(reason: "Screen capture stopped: \(error?.localizedDescription ?? "unknown")")
        }

        streamer.start(config: Self.initialConfig) { [weak self] error in
            guard let self, !self.ended else { return }
            if let error {
                self.end(reason: "Screen capture failed: \(error.localizedDescription). Check Screen Recording permission.")
                return
            }
            let welcome = ControlMessage.Welcome(
                hostName: NetworkInfo.hostName,
                displayWidth: Int(self.streamer.displaySize.width),
                displayHeight: Int(self.streamer.displaySize.height),
                streamWidth: self.streamer.streamSize.width,
                streamHeight: self.streamer.streamSize.height,
                state: self.state()
            )
            self.lastSentState = welcome.state
            self.send(.welcome(welcome))
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func send(_ message: ControlMessage) {
        guard let data = try? ControlCodec.encode(message) else { return }
        connection.sendText(data)
        if case .state(let s) = message { lastSentState = s }
    }

    func end(reason: String) {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        timer = nil
        input.releaseAll()
        streamer.stop()
        send(.bye(.init(reason: String(reason.prefix(200)))))
        connection.close(code: 1000, reason: "Session ended")
        onEnd?(reason)
    }

    private func tick() {
        let current = state()
        if current != lastSentState { send(.state(current)) }
        if ProcessInfo.processInfo.systemUptime - lastActivity > Self.idleTimeout {
            end(reason: "Ended after 15 minutes without input")
        }
    }

    private func receive(_ data: Data) {
        let message: WebClientMessage
        do {
            message = try WebClientMessage.decode(data)
        } catch {
            end(reason: "Invalid message from the phone")
            return
        }
        switch message {
        case .frameAck(let seq):
            // Ignore acks for frames we haven't sent (wrapping arithmetic).
            if seq &- ackedSeq <= sentSeq &- ackedSeq { ackedSeq = seq }
        case .control(let control):
            handle(control)
        case .pair, .hello:
            end(reason: "Unexpected message")
        }
    }

    private func handle(_ message: ControlMessage) {
        switch message {
        case .pointer, .scroll, .key, .text:
            lastActivity = ProcessInfo.processInfo.systemUptime
            guard limiter.allow(now: lastActivity) else { return }
            input.handle(message)
        case .requestKeyframe:
            streamer.requestKeyframe()
        case .streamConfig(let c):
            lastActivity = ProcessInfo.processInfo.systemUptime
            streamer.update(config: .init(maxWidth: c.maxWidth, fps: c.fps, bitrateKbps: c.bitrateKbps))
        case .ping(let p):
            send(.pong(p))
        case .bye(let b):
            end(reason: "Phone said: \(b.reason)")
        default:
            end(reason: "Unexpected message")
        }
    }
}
