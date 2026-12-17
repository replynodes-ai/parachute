import CoreMedia
import Foundation
import ParachuteProtocol
import VideoToolbox

public enum VideoEncoderError: Error {
    case create(OSStatus)
    case property(String, OSStatus)
}

/// Hardware H.264 encoder tuned for interactive screen sharing: low-latency rate
/// control, no B-frames, keyframes on request.
final class VideoEncoder {
    private var session: VTCompressionSession?
    private(set) var width = 0
    private(set) var height = 0

    /// Called on a VideoToolbox thread. The owner hops to its own queue.
    var onEncoded: ((VideoFrame) -> Void)?

    deinit { invalidate() }

    func configure(width: Int, height: Int, fps: Int, bitrateKbps: Int) throws {
        invalidate()
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else { throw VideoEncoderError.create(status) }

        func set(_ key: CFString, _ value: CFTypeRef, _ name: String) throws {
            let s = VTSessionSetProperty(newSession, key: key, value: value)
            guard s == noErr else { throw VideoEncoderError.property(name, s) }
        }
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue, "RealTime")
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, "AllowFrameReordering")
        try set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel, "ProfileLevel")
        try set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrateKbps * 1000), "AverageBitRate")
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps), "ExpectedFrameRate")
        // Safety net: a keyframe at least every 10 s even if the phone never asks.
        try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 10), "MaxKeyFrameInterval")
        VTCompressionSessionPrepareToEncodeFrames(newSession)

        session = newSession
        self.width = width
        self.height = height
    }

    func setBitrate(kbps: Int) {
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: kbps * 1000))
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool) {
        guard let session else { return }
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            if let frame = self.makeFrame(sampleBuffer) {
                self.onEncoded?(frame)
            }
        }
    }

    func invalidate() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func makeFrame(_ sampleBuffer: CMSampleBuffer) -> VideoFrame? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return nil }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        var parameterSets: [Data] = []
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            parameterSets = Self.parameterSets(of: format)
        }

        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let micros = pts.isValid ? UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000)) : 0
        return VideoFrame(
            isKeyframe: isKeyframe,
            ptsMicros: micros,
            width: UInt16(clamping: width),
            height: UInt16(clamping: height),
            parameterSets: parameterSets,
            avcc: data
        )
    }

    /// SPS and PPS from the format description. VideoToolbox uses 4-byte NAL length
    /// prefixes for H.264 output, which is what `VideoFrame` expects.
    private static func parameterSets(of format: CMFormatDescription) -> [Data] {
        var count = 0
        var headerLength: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength
        ) == noErr else { return [] }
        assert(headerLength == 4, "expected 4-byte NAL length prefixes")

        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return sets
    }
}
