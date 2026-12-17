import Foundation
import Network
import ParachuteProtocol

/// Wraps one QUIC stream (an `NWConnection`) and speaks the Parachute framing:
/// length-prefixed control and video messages.
///
/// All callbacks run on `queue`, and all methods must be called on `queue`.
public final class FramedConnection {
    public let connection: NWConnection
    public let queue: DispatchQueue

    public var onReady: (() -> Void)?
    public var onControl: ((ControlMessage) -> Void)?
    public var onVideo: ((VideoFrame) -> Void)?
    public var onClose: ((Error?) -> Void)?

    /// Messages handed to Network.framework but not yet processed. Used for video
    /// backpressure: the host skips encoding while too many frames are in flight.
    public private(set) var inFlight = 0
    public private(set) var isClosed = false
    public private(set) var peerFingerprint: Data?

    public init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.peerFingerprint = ParachuteQUIC.peerFingerprint(of: self.connection)
                self.onReady?()
                self.readHeader()
            case .failed(let error):
                self.finish(error)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func send(_ message: ControlMessage) {
        do {
            try sendFrame(kind: .control, payload: ControlCodec.encode(message))
        } catch {
            finish(error)
        }
    }

    public func send(_ frame: VideoFrame) {
        do {
            try sendFrame(kind: .video, payload: frame.encoded())
        } catch {
            finish(error)
        }
    }

    /// Sends a final message, then closes once it has been handed to the network.
    public func close(saying message: ControlMessage? = nil) {
        guard !isClosed else { return }
        guard let message, let payload = try? ControlCodec.encode(message),
              let data = try? Framing.encode(kind: .control, payload: payload)
        else {
            cancel()
            return
        }
        connection.send(content: data, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.cancel()
        })
    }

    public func cancel() {
        guard !isClosed else { return }
        connection.cancel()
        finish(nil)
    }

    private func sendFrame(kind: FrameKind, payload: Data) throws {
        guard !isClosed else { return }
        let data = try Framing.encode(kind: kind, payload: payload)
        inFlight += 1
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.inFlight -= 1
            if let error { self.finish(error) }
        })
    }

    private func readHeader() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: Framing.headerSize, maximumLength: Framing.headerSize) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { self.finish(error); return }
            guard let data, data.count == Framing.headerSize else {
                self.finish(isComplete ? nil : FramingError.badHeader)
                return
            }
            do {
                let header = try Framing.parseHeader(data)
                if header.length == 0 {
                    self.deliver(kind: header.kind, payload: Data())
                    self.readHeader()
                } else {
                    self.readBody(kind: header.kind, length: header.length)
                }
            } catch {
                self.finish(error)
            }
        }
    }

    private func readBody(kind: FrameKind, length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            guard let self else { return }
            if let error { self.finish(error); return }
            guard let data, data.count == length else {
                self.finish(FramingError.badHeader)
                return
            }
            self.deliver(kind: kind, payload: data)
            self.readHeader()
        }
    }

    private func deliver(kind: FrameKind, payload: Data) {
        guard !isClosed else { return }
        do {
            switch kind {
            case .control:
                onControl?(try ControlCodec.decode(payload))
            case .video:
                onVideo?(try VideoFrame.decode(payload))
            }
        } catch {
            // Malformed or invalid input: drop the stream rather than guess.
            cancel()
        }
    }

    private func finish(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        if connection.state != .cancelled { connection.cancel() }
        let handler = onClose
        onClose = nil
        onReady = nil
        onControl = nil
        onVideo = nil
        handler?(error)
    }
}
