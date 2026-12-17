import Foundation
import ParachuteKit
import ParachuteProtocol

/// One phone controlling the Mac: a control stream, a video stream, the capture
/// pipeline and input. Runs on the server queue.
final class HostSession {
    static let idleTimeout: TimeInterval = 15 * 60
    static let maxFramesInFlight = 2

    let id: String
    let deviceFingerprint: Data
    let deviceName: String
    var onEnd: ((String) -> Void)?

    private let control: FramedConnection
    private var video: FramedConnection?
    private let input: InputInjector
    private let queue: DispatchQueue
    private let state: () -> ControlMessage.HostState
    private let streamer: ScreenStreamer
    private var limiter = RateLimiter(capacity: 600, refillPerSecond: 300)
    private var lastActivity = ProcessInfo.processInfo.systemUptime
    private var lastSentState: ControlMessage.HostState?
    private var ended = false
    private var timer: DispatchSourceTimer?

    init(id: String, deviceFingerprint: Data, deviceName: String, control: FramedConnection,
         input: InputInjector, queue: DispatchQueue, state: @escaping () -> ControlMessage.HostState) {
        self.id = id
        self.deviceFingerprint = deviceFingerprint
        self.deviceName = deviceName
        self.control = control
        self.input = input
        self.queue = queue
        self.state = state
        self.streamer = ScreenStreamer(queue: queue)
    }

    func begin() {
        control.onControl = { [weak self] message in self?.handle(message) }
        control.onClose = { [weak self] _ in self?.end(reason: "Disconnected") }

        streamer.shouldEncode = { [weak self] in
            guard let video = self?.video, !video.isClosed else { return false }
            return video.inFlight < HostSession.maxFramesInFlight
        }
        streamer.onFrame = { [weak self] frame in
            self?.video?.send(frame)
        }
        streamer.onStopped = { [weak self] error in
            self?.end(reason: "Screen capture stopped: \(error?.localizedDescription ?? "unknown")")
        }

        streamer.start(config: .init()) { [weak self] error in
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
            self.control.send(.welcome(welcome))
        }

        // Every 2 s: push state changes (lock, Away mode) and enforce the idle timeout.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func attachVideo(_ stream: FramedConnection) {
        video?.cancel()
        video = stream
        stream.onControl = { _ in } // nothing expected from the phone on this stream
        stream.onClose = { [weak self, weak stream] _ in
            guard let self, self.video === stream else { return }
            self.video = nil
        }
        streamer.requestKeyframe()
    }

    func send(_ message: ControlMessage) {
        control.send(message)
        if case .state(let s) = message { lastSentState = s }
    }

    func end(reason: String) {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        timer = nil
        input.releaseAll()
        streamer.stop()
        video?.cancel()
        control.close(saying: .bye(.init(reason: String(reason.prefix(200)))))
        onEnd?(reason)
    }

    private func tick() {
        let current = state()
        if current != lastSentState { send(.state(current)) }
        if ProcessInfo.processInfo.systemUptime - lastActivity > Self.idleTimeout {
            end(reason: "Ended after 15 minutes without input")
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
            control.send(.pong(p))
        case .bye(let b):
            end(reason: "iPhone said: \(b.reason)")
        default:
            // Pairing or session messages mid-session are protocol errors.
            end(reason: "Unexpected message")
        }
    }
}
