import AppKit
import CoreMedia
import Foundation
import ParachuteProtocol
import ScreenCaptureKit

/// Captures the main display with ScreenCaptureKit at the phone's target size and
/// feeds frames to the hardware encoder. Our own windows (the Away mode curtain) are
/// excluded from the capture, so the phone sees the real desktop.
///
/// Callbacks and state live on `queue` (the server queue).
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Config: Equatable {
        var maxWidth = 1920
        var fps = 60
        var bitrateKbps = 8_000
    }

    let queue: DispatchQueue
    private(set) var config = Config()
    private(set) var displaySize = CGSize.zero      // points
    private(set) var streamSize = (width: 0, height: 0) // pixels

    /// Return false to skip a frame before encoding (backpressure).
    var shouldEncode: () -> Bool = { true }
    var onFrame: ((VideoFrame) -> Void)?
    var onStopped: ((Error?) -> Void)?

    private var stream: SCStream?
    private let encoder = VideoEncoder()
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.zero
    private var keyframePending = true
    private(set) var droppedFrames = 0

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
        encoder.onEncoded = { [weak self] frame in
            self?.queue.async { self?.onFrame?(frame) }
        }
    }

    /// Starts capture. Call from any thread; completion runs on `queue`.
    func start(config: Config, completion: @escaping (Error?) -> Void) {
        Task {
            do {
                try await self.startCapture(config: config)
                self.queue.async { completion(nil) }
            } catch {
                self.queue.async { completion(error) }
            }
        }
    }

    func stop() {
        let current = stream
        stream = nil
        encoder.invalidate()
        lastPixelBuffer = nil
        Task { try? await current?.stopCapture() }
    }

    /// Next frame is a keyframe. If the screen is static, re-encode the last frame now
    /// so a newly attached phone doesn't wait for the screen to change.
    func requestKeyframe() {
        keyframePending = true
        if let buffer = lastPixelBuffer, shouldEncode() {
            keyframePending = false
            encoder.encode(buffer, pts: CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000)), forceKeyframe: true)
        }
    }

    func update(config newConfig: Config) {
        guard newConfig != config else { return }
        if newConfig.maxWidth == config.maxWidth && newConfig.fps == config.fps {
            config = newConfig
            encoder.setBitrate(kbps: newConfig.bitrateKbps)
            return
        }
        stop()
        start(config: newConfig) { [weak self] error in
            if let error { self?.onStopped?(error) }
        }
    }

    // MARK: - Capture

    private func startCapture(config: Config) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "Parachute", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display to capture"])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        // Target size: the display's pixel size, capped at maxWidth, even numbers.
        // SCDisplay sizes are in points; the display mode knows the real pixel size.
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let pixelWidth = Double(mode?.pixelWidth ?? display.width)
        let pixelHeight = Double(mode?.pixelHeight ?? display.height)
        let targetWidth = Self.even(min(Double(config.maxWidth), pixelWidth))
        let targetHeight = Self.even(Double(targetWidth) * pixelHeight / pixelWidth)

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = targetWidth
        streamConfig.height = targetHeight
        streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        streamConfig.queueDepth = 4
        streamConfig.showsCursor = true
        streamConfig.capturesAudio = false // audio arrives in week 3

        try encoder.configure(width: targetWidth, height: targetHeight, fps: config.fps, bitrateKbps: config.bitrateKbps)

        let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await newStream.startCapture()

        queue.sync {
            self.config = config
            self.displaySize = CGSize(width: display.width, height: display.height)
            self.streamSize = (targetWidth, targetHeight)
            self.stream = newStream
            self.keyframePending = true
        }
    }

    private static func even(_ value: Double) -> Int {
        max(2, Int(value.rounded()) & ~1)
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stream === self.stream, sampleBuffer.isValid else { return }
        // Only complete frames carry new pixels; idle/blank frames are skipped.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        lastPixelBuffer = pixelBuffer
        lastPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        guard shouldEncode() else {
            // Skipping before encoding keeps the H.264 stream decodable.
            droppedFrames += 1
            return
        }
        let force = keyframePending
        keyframePending = false
        encoder.encode(pixelBuffer, pts: lastPTS, forceKeyframe: force)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, stream === self.stream else { return }
            self.stream = nil
            self.onStopped?(error)
        }
    }
}
